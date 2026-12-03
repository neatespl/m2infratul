<#
  KlinikaXP - automatyczna aktualizacja klientow + stan serwera (Marcel2: R = Radiowa, W = Woloska).

  Tryb Klient (domyslny): Endpoint Central -> skrypt niestandardowy komputera (konto SYSTEM), bez argumentow.
    1. lokalizacja z adresu IP (10.1.* = R, 10.2.* = W), awaryjnie z nazwy witryny AD
    2. instalator: najnowsza "Aktualizacja skrocona ... do wersji X" w folderze KlinikaXP na QNAP lokalizacji
       (wersja z wlasciwosci pliku: Szczegoly -> Nazwa produktu); pelnych instalatorow nie uruchamia
    3. WARUNEK: KlinikaXP na serwerze WLASNEJ lokalizacji ma juz te wersje - stan.txt z trybu Serwer
       (klinika.exe serwera >= X, pelny numer, np. 5.42.1.7). Do tego czasu komputer czeka (kod 10).
       Brak aktualnego stanu serwera = brak aktualizacji (kod 27). Wersja bazy (ADM_PAR) tylko informacyjnie.
    4. pomija komputer, na ktorym KlinikaXP jest uruchomiona; instaluje po cichu; sprawdza wersje klinika.exe
    5. log: lokalnie C:\ProgramData\KlinikaXP-update\, na serwerze \\serwer\KlinikaXP$\logi\<komputer>.log
       i stan \\serwer\KlinikaXP$\klienci\<komputer>.txt

  Tryb Serwer: zadanie harmonogramu co godzine na M2RAPP01 / M2SRVAPP20 (zaklada klinikaxp-serwer-setup.ps1).
    Czyta wersje klinika.exe serwera (warunek dla klientow) i bazy (isql, ADM_PAR - informacyjnie) -> stan.txt;
    stany klientow -> podsumowanie.txt/.csv

  Kody wyjscia (Klient):
    0  zaktualizowano / juz aktualna
    10 pominiety: czeka na aktualizacje serwera, KlinikaXP uruchomiona, instalator swiezy (<60 min), brak KlinikaXP
    20 brak instalatora skroconego          21 instalator za maly (uszkodzone pobieranie?)
    22 instalator przekroczyl czas          23 instalator zakonczyl sie bledem
    24 po instalacji wersja sie nie zgadza  25 wersja za stara na aktualizacje skrocona - zainstaluj recznie pelna
    26 nieznana lokalizacja / brak dostepu do instalatorow
    27 brak aktualnego stanu serwera (nie wiadomo, jaka wersje ma serwer)        29 wyjatek
  Kody wyjscia (Serwer): 0 OK, 28 blad odczytu klinika.exe lub bazy (szczegoly w stan.txt: blad=), 29 wyjatek.
#>
param(
  [ValidateSet('Klient', 'Serwer')][string]$Tryb = 'Klient',
  [ValidateSet('R', 'W')][string]$Lokalizacja,           # Klient: wymus lokalizacje (domyslnie z IP / witryny AD)
  [string]$Instalatory = '',                             # Klient: inny folder z instalatorami niz w $Lokalizacje
  [string]$SerwerStanu = '',                             # Klient: inny udzial stanu niz w $Lokalizacje (np. \\M2SRVAPP20\KlinikaXP$)
  [string]$AppDir      = 'C:\BRI\KlinikaXP',
  [string]$Folder      = 'C:\KlinikaXP-aktualizacje',    # Serwer: folder udostepniony jako KlinikaXP$
  [string]$Baza        = '',                             # Serwer: plik .FDB (puste = najwiekszy *.FDB w $AppDir\Data, potem w C:\BRI)
  [string]$LogDir      = 'C:\ProgramData\KlinikaXP-update',
  [int]$MinSizeMB      = 50,
  [int]$MinAgeMin      = 60,
  [int]$TimeoutMin     = 15,
  [int]$MaxStanH       = 6                               # Klient: stan serwera starszy niz tyle godzin = nieaktualny
)

# Lokalizacje: udzialy stanu (nazwa, potem IP) i folder instalatorow na lokalnym QNAP (to samo co X:\ na komputerach).
$Lokalizacje = @{
  R = @{ Ip = '^10\.1\.'; Witryna = 'RADIOW'; Serwery = @('M2RAPP01', '10.1.1.14'); Instalatory = '\\QRADIOWA\Public\KlinikaXP' }
  W = @{ Ip = '^10\.2\.'; Witryna = 'WOLOSK'; Serwery = @('M2SRVAPP20', '10.2.1.2'); Instalatory = '' }   # TODO: QNAP Woloska (net use X:)
}

$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Force $LogDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$Log = if ($Tryb -eq 'Serwer') { Join-Path $LogDir "serwer-$(Get-Date -Format 'yyyyMM').log" } else { Join-Path $LogDir "update-$stamp.log" }
$script:Srv = $null; $script:Cur = $null; $script:Target = $null
$script:RunLines = New-Object System.Collections.Generic.List[string]

function Log([string]$m) {
  $l = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m"
  Add-Content -LiteralPath $Log -Value $l -Encoding UTF8
  $script:RunLines.Add($l)
  Write-Host $l
}

function Read-KV([string]$path) {
  $h = @{}
  foreach ($l in (Get-Content -LiteralPath $path -Encoding UTF8)) { if ($l -match '^\s*([^=#]+?)\s*=(.*)$') { $h[$matches[1]] = $matches[2].Trim() } }
  $h
}

function ConvertTo-Ver([string]$s) { if ($s -match '\d+(\.\d+){1,3}') { [version]$matches[0] } else { $null } }

function Done([int]$code, [string]$msg) {
  Log "WYNIK ($code): $msg"
  if ($Tryb -eq 'Klient' -and $script:Srv) {
    try {
      $st = @("czas=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", "komputer=$env:COMPUTERNAME", "wersja=$($script:Cur)",
              "docelowa=$($script:Target)", "kod=$code", "opis=$msg")
      Set-Content -LiteralPath (Join-Path $script:Srv "klienci\$env:COMPUTERNAME.txt") -Value $st -Encoding UTF8
      $rl = Join-Path $script:Srv "logi\$env:COMPUTERNAME.log"
      if ((Test-Path -LiteralPath $rl) -and (Get-Item -LiteralPath $rl).Length -gt 1MB) { Move-Item -LiteralPath $rl -Destination "$rl.old" -Force }
      Add-Content -LiteralPath $rl -Value $script:RunLines -Encoding UTF8
    } catch { Write-Host "Nie zapisano stanu na serwerze $($script:Srv): $($_.Exception.Message)" }
  }
  exit $code
}

try {
  if ($Tryb -eq 'Serwer') {
    # ------------------------------------------------------------------ SERWER
    Log "--- stan serwera $env:COMPUTERNAME"
    foreach ($d in 'logi', 'klienci') { if (-not (Test-Path -LiteralPath (Join-Path $Folder $d))) { throw "brak $Folder\$d - uruchom klinikaxp-serwer-setup.ps1" } }
    $blad = @()

    $db = $null
    if ($Baza) { $db = Get-Item -LiteralPath $Baza }
    else {
      # Test-Path + LiteralPath: w PS 5.1 -Recurse po nieistniejacej sciezce przeszukuje caly dysk
      foreach ($d in @((Join-Path $AppDir 'Data'), 'C:\BRI')) {
        if ($db -or -not (Test-Path -LiteralPath $d)) { continue }
        try { $db = Get-ChildItem -LiteralPath $d -Filter '*.FDB' -File -Recurse -Depth 3 -ErrorAction SilentlyContinue | Sort-Object Length -Descending | Select-Object -First 1 }
        catch { $blad += "szukanie *.FDB w ${d}: $($_.Exception.Message)" }
      }
    }
    $isql = Get-ChildItem -Path 'C:\Program Files*\Firebird\Firebird_*\bin\isql.exe' -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
    if (-not $db) { $blad += 'nie znaleziono pliku *.FDB (podaj -Baza)' }
    if (-not $isql) { $blad += 'nie znaleziono isql.exe (Firebird)' }

    $ver = @{}
    if ($db -and $isql) {
      $pf = Join-Path $LogDir 'firebird.txt'   # haslo SYSDBA, gdy inne niz domyslne (plik tylko dla Administratorow/SYSTEM)
      $fbPass = if (Test-Path -LiteralPath $pf) { (Get-Content -LiteralPath $pf -TotalCount 1).Trim() } else { 'masterkey' }
      $sql = Join-Path $env:TEMP 'klinikaxp-stan.sql'; $out = Join-Path $env:TEMP 'klinikaxp-stan.out'; $err = Join-Path $env:TEMP 'klinikaxp-stan.err'
      Set-Content -LiteralPath $sql -Encoding ASCII -Value @(
        'SET HEADING OFF;',
        "SELECT TRIM(PARAM) || '=' || TRIM(COALESCE(VALUE_S, '')) FROM ADM_PAR WHERE PARAM IN ('Glowna wersja systemu', 'Wersja bazy danych');")
      $p = Start-Process -FilePath $isql.FullName -NoNewWindow -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err `
             -ArgumentList '-q', '-user', 'SYSDBA', '-password', $fbPass, '-ch', 'WIN1250', '-i', "`"$sql`"", "`"localhost:$($db.FullName)`""
      foreach ($l in (Get-Content -LiteralPath $out)) { if ($l -match '^\s*(Glowna wersja systemu|Wersja bazy danych)=(.*)$') { $ver[$matches[1]] = $matches[2].Trim() } }
      if (-not $ver['Glowna wersja systemu']) { $blad += "isql (kod $($p.ExitCode)): $(((Get-Content -LiteralPath $err -Raw) + '') -replace '\s+', ' ')".Trim() }
      Remove-Item -LiteralPath $sql, $out, $err -Force -ErrorAction SilentlyContinue
    }
    $srvExe = Join-Path $AppDir 'bin\klinika.exe'
    $srvVer = if (Test-Path -LiteralPath $srvExe) { ConvertTo-Ver (Get-Item -LiteralPath $srvExe).VersionInfo.FileVersion } else { $null }
    if (-not $srvVer) { $blad += "brak wersji $srvExe (podaj -AppDir) - klienci nie beda aktualizowani" }

    $stanTxt = @(
      "czas=$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
      "serwer=$env:COMPUTERNAME",
      "baza=$(if ($db) { $db.FullName })",
      "glowna_wersja_systemu=$($ver['Glowna wersja systemu'])",
      "wersja_bazy_danych=$($ver['Wersja bazy danych'])",
      "klinika_serwer=$srvVer",
      "blad=$($blad -join '; ')")
    $tmp = Join-Path $Folder 'stan.tmp'
    Set-Content -LiteralPath $tmp -Value $stanTxt -Encoding UTF8
    try { Move-Item -LiteralPath $tmp -Destination (Join-Path $Folder 'stan.txt') -Force }
    catch { Copy-Item -LiteralPath $tmp -Destination (Join-Path $Folder 'stan.txt') -Force; Remove-Item -LiteralPath $tmp -Force }
    Log "baza $(if ($db) { $db.FullName }): Glowna wersja systemu '$($ver['Glowna wersja systemu'])', Wersja bazy danych '$($ver['Wersja bazy danych'])'; klinika.exe serwera $srvVer"

    # podsumowanie klientow
    $rows = @(foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $Folder 'klienci') -Filter '*.txt' -File)) {
      $h = Read-KV $f.FullName
      $uw = @()
      $wv = ConvertTo-Ver $h['wersja']
      if ($wv -and $srvVer -and $wv -gt $srvVer) { $uw += 'NOWSZY NIZ SERWER' }
      if ($f.LastWriteTime -lt (Get-Date).AddDays(-7)) { $uw += 'brak raportu >7 dni' }
      [pscustomobject]@{ Komputer = $h['komputer']; Wersja = $h['wersja']; Kod = $h['kod']; Czas = $h['czas']; Uwagi = ($uw -join ', '); Opis = $h['opis'] }
    }) | Sort-Object Komputer
    $rows = @($rows)
    $byVer = @($rows | Group-Object Wersja | Sort-Object Name | ForEach-Object { "$($_.Name) x$($_.Count)" })
    $txt = @(
      "KlinikaXP - stan na $(Get-Date -Format 'yyyy-MM-dd HH:mm') (serwer $env:COMPUTERNAME)",
      "klinika.exe na serwerze: $srvVer  <- komputery aktualizuja sie najwyzej do tej wersji",
      "Baza: $(if ($db) { $db.FullName }) - Glowna wersja systemu $($ver['Glowna wersja systemu']), Wersja bazy danych $($ver['Wersja bazy danych'])",
      $(if ($blad) { "BLAD: $($blad -join '; ')" }),
      "Komputery: $($rows.Count); wersje: $($byVer -join ', ')",
      'Kody: 0 aktualna/zaktualizowana, 10 pominieta (czeka na serwer / program uruchomiony), 2x blad - szczegoly w logi\<komputer>.log',
      '')
    $txt += ($rows | Format-Table -AutoSize -Wrap | Out-String -Width 250)
    Set-Content -LiteralPath (Join-Path $Folder 'podsumowanie.txt') -Value $txt -Encoding UTF8
    $rows | Export-Csv -LiteralPath (Join-Path $Folder 'podsumowanie.csv') -NoTypeInformation -Delimiter ';' -Encoding UTF8
    Log "podsumowanie: $($rows.Count) komputerow ($($byVer -join ', '))"
    if ($blad) { Log "BLAD: $($blad -join '; ')"; exit 28 }
    exit 0
  }

  # -------------------------------------------------------------------- KLIENT
  Get-ChildItem -LiteralPath $LogDir -File | Where-Object { $_.Name -match '^(update|inno)-' -and $_.LastWriteTime -lt (Get-Date).AddDays(-90) } | Remove-Item -Force
  Log "Komputer $env:COMPUTERNAME, konto $(whoami), PS $($PSVersionTable.PSVersion)"
  $exe = Join-Path $AppDir 'bin\klinika.exe'
  if (-not (Test-Path -LiteralPath $exe)) { Done 10 "brak $exe - KlinikaXP nie jest tu zainstalowana" }
  $script:Cur = ConvertTo-Ver (Get-Item -LiteralPath $exe).VersionInfo.FileVersion
  Log "Zainstalowana wersja: $($script:Cur)"

  # lokalizacja
  $ips = @([Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object { $_.OperationalStatus -eq 'Up' } |
           ForEach-Object { $_.GetIPProperties().UnicastAddresses } | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } |
           ForEach-Object { $_.Address.ToString() })
  $site = ''
  try { $site = [DirectoryServices.ActiveDirectory.ActiveDirectorySite]::GetComputerSite().Name } catch { }
  $lok = $Lokalizacja
  if (-not $lok) { foreach ($k in 'R', 'W') { if ($ips -match $Lokalizacje[$k].Ip) { $lok = $k; break } } }
  if (-not $lok -and $site) { foreach ($k in 'R', 'W') { if ($site -match $Lokalizacje[$k].Witryna) { $lok = $k; break } } }
  Log "IP: $($ips -join ', '); witryna AD: $site; lokalizacja: $lok"
  $cfg = if ($lok) { $Lokalizacje[$lok] } else { @{ Serwery = @(); Instalatory = '' } }

  # udzial stanu serwera (brak nie przeszkadza, dopoki nie trzeba aktualizowac)
  $kand = if ($SerwerStanu) { @($SerwerStanu) } else { @($cfg.Serwery | ForEach-Object { '\\' + $_ + '\KlinikaXP$' }) }
  foreach ($c in $kand) { if (Test-Path -LiteralPath (Join-Path $c 'stan.txt')) { $script:Srv = $c; break } }
  Log "Stan serwera: $(if ($script:Srv) { $script:Srv } else { "BRAK DOSTEPU ($($kand -join ', '))" })"

  # instalator
  $share = if ($Instalatory) { $Instalatory } else { $cfg.Instalatory }
  if (-not $share) { Done 26 "brak folderu instalatorow dla lokalizacji '$lok' (uzupelnij `$Lokalizacje w skrypcie albo podaj -Instalatory)" }
  if (-not (Test-Path -LiteralPath $share)) { Done 26 "brak dostepu do $share (konto $(whoami))" }
  $all = @(foreach ($f in (Get-ChildItem -LiteralPath $share -Filter '*.exe' -File)) {
    $vi = $f.VersionInfo
    $opis = ("$($vi.ProductName)").Trim()
    $v = ConvertTo-Ver "$opis $($vi.FileDescription)"
    if ($v) { [pscustomobject]@{ Plik = $f; Wersja = $v; Skrocona = ("$opis $($vi.FileDescription)" -match '(?i)skr.con'); Opis = $opis } }
  })
  $short = @($all | Where-Object { $_.Skrocona } | Sort-Object @{ e = { $_.Wersja }; Descending = $true }, @{ e = { $_.Plik.LastWriteTime }; Descending = $true })
  $full = @($all | Where-Object { -not $_.Skrocona } | Sort-Object Wersja -Descending)
  if (-not $short) { Done 20 "w $share brak instalatora 'Aktualizacja skrocona ... do wersji X' (Nazwa produktu)" }
  $inst = $short[0]
  $script:Target = $inst.Wersja
  $sizeMB = [math]::Round($inst.Plik.Length / 1MB, 1)
  $ageMin = [int]((Get-Date) - $inst.Plik.LastWriteTime).TotalMinutes
  Log "Instalator: $($inst.Plik.Name), $sizeMB MB, $($inst.Plik.LastWriteTime.ToString('yyyy-MM-dd HH:mm')), '$($inst.Opis)'"
  if ($full -and $full[0].Wersja -gt $script:Target) { Log "UWAGA: pelny instalator $($full[0].Plik.Name) ($($full[0].Wersja)) jest nowszy - pelnych nie instaluje automatycznie" }
  if ($script:Cur -ge $script:Target) { Done 0 "aktualna ($($script:Cur))" }
  if ($script:Target.Major -ne $script:Cur.Major -or ($script:Target.Minor - $script:Cur.Minor) -gt 1) {
    Done 25 "wersja $($script:Cur) za stara na aktualizacje skrocona do $($script:Target) - zainstaluj recznie pelna wersje"
  }

  # warunek: KlinikaXP na serwerze tej lokalizacji juz w tej (lub nowszej) wersji
  if (-not $script:Srv) { Done 27 "brak dostepu do stanu serwera ($($kand -join ', ')) - bez potwierdzenia wersji serwera nie aktualizuje" }
  $stan = Read-KV (Join-Path $script:Srv 'stan.txt')
  Log "Stan serwera: czas $($stan['czas']), baza '$($stan['glowna_wersja_systemu'])' (schemat $($stan['wersja_bazy_danych'])), klinika.exe serwera $($stan['klinika_serwer'])$(if ($stan['blad']) { ", BLAD: $($stan['blad'])" })"
  $stanCzas = [datetime]::MinValue
  [void][datetime]::TryParseExact([string]$stan['czas'], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$stanCzas)
  if (((Get-Date) - $stanCzas).TotalHours -gt $MaxStanH) { Done 27 "stan serwera nieaktualny ($($stan['czas'])) - sprawdz zadanie 'KlinikaXP - stan serwera' na serwerze" }
  $srvVer = ConvertTo-Ver $stan['klinika_serwer']
  if (-not $srvVer) { Done 27 "serwer nie podal wersji klinika.exe ($($stan['blad']))" }
  if ($srvVer -lt $script:Target) { Done 10 "czekam na aktualizacje serwera: klinika.exe serwera $srvVer < $($script:Target)" }
  Log "Serwer ma $srvVer >= $($script:Target) - mozna aktualizowac"

  if ($sizeMB -lt $MinSizeMB) { Done 21 "instalator podejrzanie maly ($sizeMB MB < $MinSizeMB MB) - pobierz ponownie" }
  if ($ageMin -lt $MinAgeMin) { Done 10 "instalator swiezy ($ageMin min) - moze sie jeszcze kopiuje, pomijam" }
  if (Get-Process | Where-Object { $_.Path -like "$AppDir\*" }) { Done 10 'KlinikaXP jest uruchomiona - pomijam, sprobuje nastepnym razem' }

  # uprawnienie, ktore i tak nadaje instalator (jego wlasny krok potrafi zawiesc w trybie cichym - kod 7)
  $sidUsers = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')   # BUILTIN\Uzytkownicy, niezaleznie od jezyka
  $acl = Get-Acl -LiteralPath $AppDir
  $has = $acl.Access | Where-Object { -not $_.IsInherited -and $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]) -eq $sidUsers -and
                                      ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::Modify) -eq [Security.AccessControl.FileSystemRights]::Modify }
  if (-not $has) {
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sidUsers, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    Set-Acl -LiteralPath $AppDir -AclObject $acl
    Log "Nadano BUILTIN\Uzytkownicy Modify na $AppDir"
  }

  $ilog = Join-Path $LogDir "inno-$($inst.Plik.BaseName)-$stamp.log"
  Log "Instalacja: $($inst.Plik.FullName) /VERYSILENT ..."
  $p = Start-Process -FilePath $inst.Plik.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/LOG=`"$ilog`"" -PassThru
  if (-not $p.WaitForExit($TimeoutMin * 60000)) { $p.Kill(); Done 22 "instalator przekroczyl $TimeoutMin min - przerwany (log: $ilog)" }
  Log "Kod wyjscia instalatora: $($p.ExitCode)"
  if (Test-Path -LiteralPath $ilog) { Select-String -LiteralPath $ilog -Pattern 'PrepareToInstall failed|Installation process succeeded|Caught EAbort' | ForEach-Object { Log "  inno: $($_.Line.Trim())" } }

  $old = $script:Cur
  $script:Cur = ConvertTo-Ver (Get-Item -LiteralPath $exe).VersionInfo.FileVersion
  if ($p.ExitCode -ne 0) { Done 23 "instalator zakonczyl sie kodem $($p.ExitCode), wersja $($script:Cur) (log: $ilog)" }
  if ($script:Cur -lt $script:Target) { Done 24 "po instalacji wersja $($script:Cur) < $($script:Target) (log: $ilog)" }
  Done 0 "zaktualizowano $old -> $($script:Cur)"
}
catch { Done 29 "wyjatek: $($_.Exception.Message) (linia $($_.InvocationInfo.ScriptLineNumber))" }
