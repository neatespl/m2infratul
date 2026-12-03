<#
  KlinikaXP - cicha aktualizacja klienta (Marcel2).
  Uruchamiane jako SYSTEM (ManageEngine Endpoint Central: Custom Script) albo recznie jako administrator.

  Zasady:
   - instaluje TYLKO wersje zatwierdzona w \\QRADIOWA\Public\KlinikaXP\zatwierdzona_wersja.txt
     (np. "5.42.01.07"; zatwierdzac PO aktualizacji bazy danych - klient nowszy od bazy nie polaczy sie z nia)
   - pomija komputer, gdy KlinikaXP jest uruchomiona albo ma juz te wersje
   - instalator: najnowszy xp_*.exe, ktorego ProductName zawiera zatwierdzona wersje, min. 50 MB, starszy niz 1 h
   - przed instalacja nadaje BUILTIN\Uzytkownicy Modify na katalog programu (to samo robi instalator;
     jego wlasny krok potrafi skonczyc sie bledem -1 w trybie cichym i przerwac aktualizacje)

  Kody wyjscia: 0 = zaktualizowano / juz aktualna, 10 = pominiety (program uruchomiony / brak zatwierdzenia),
                20+ = blad (szczegoly w logu C:\ProgramData\KlinikaXP-update\)
#>
param(
  [string]$Share   = '\\QRADIOWA\Public\KlinikaXP',
  [string]$AppDir  = 'C:\BRI\KlinikaXP',
  [int]$MinSizeMB  = 50,
  [int]$MinAgeMin  = 60,
  [int]$TimeoutMin = 15
)
$ErrorActionPreference = 'Stop'
$LogDir = 'C:\ProgramData\KlinikaXP-update'
New-Item -ItemType Directory -Force $LogDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$Log = Join-Path $LogDir "update-$stamp.log"
function Log($m) { $l = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m"; Add-Content -Path $Log -Value $l -Encoding UTF8; Write-Output $l }
function Done([int]$code, $msg) { Log "WYNIK ($code): $msg"; exit $code }

try {
  Log "Komputer $env:COMPUTERNAME, konto $(whoami)"
  $exe = Join-Path $AppDir 'bin\klinika.exe'
  if (-not (Test-Path $exe)) { Done 10 "brak $exe - KlinikaXP nie jest tu zainstalowana" }
  $cur = [version](Get-Item $exe).VersionInfo.FileVersion
  Log "Zainstalowana wersja: $cur"

  $approvedFile = Join-Path $Share 'zatwierdzona_wersja.txt'
  if (-not (Test-Path $approvedFile)) { Done 10 "brak $approvedFile - nic nie jest zatwierdzone" }
  $approved = [version]((Get-Content $approvedFile -TotalCount 1).Trim())
  Log "Zatwierdzona wersja: $approved"
  if ($cur -ge $approved) { Done 0 "aktualna ($cur)" }

  if (Get-Process | Where-Object { $_.Path -like "$AppDir*" }) { Done 10 "KlinikaXP jest uruchomiona - pomijam, sprobuje nastepnym razem" }

  $cands = Get-ChildItem $Share -Filter 'xp_*.exe' | Where-Object { $_.VersionInfo.ProductName -match [regex]::Escape($approved.ToString()) } |
           Sort-Object LastWriteTime -Descending
  if (-not $cands) { Done 20 "na udziale brak instalatora z wersja $approved w ProductName" }
  $inst = $cands | Select-Object -First 1
  $sizeMB = [math]::Round($inst.Length / 1MB, 1)
  $ageMin = [int]((Get-Date) - $inst.LastWriteTime).TotalMinutes
  Log "Instalator: $($inst.Name), $sizeMB MB, $ageMin min, '$($inst.VersionInfo.ProductName.Trim())'"
  if ($sizeMB -lt $MinSizeMB) { Done 21 "instalator podejrzanie maly ($sizeMB MB < $MinSizeMB MB) - pobierz ponownie" }
  if ($ageMin -lt $MinAgeMin) { Done 10 "instalator swiezy ($ageMin min) - moze sie jeszcze kopiuje, pomijam" }

  # uprawnienie, ktore i tak nadaje instalator (jego wlasny krok bywa zawodny w trybie cichym)
  $sidUsers = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')   # BUILTIN\Uzytkownicy (niezaleznie od jezyka)
  $acl = Get-Acl $AppDir
  $has = $acl.Access | Where-Object { -not $_.IsInherited -and $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]) -eq $sidUsers -and ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::Modify) -eq [Security.AccessControl.FileSystemRights]::Modify }
  if (-not $has) {
    $rule = New-Object Security.AccessControl.FileSystemAccessRule($sidUsers, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule); Set-Acl $AppDir $acl
    Log "Nadano BUILTIN\Uzytkownicy Modify na $AppDir"
  }

  $ilog = Join-Path $LogDir "inno-$($inst.BaseName)-$stamp.log"
  Log "Instalacja: $($inst.FullName) /VERYSILENT ..."
  $p = Start-Process $inst.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/LOG=`"$ilog`"" -PassThru
  if (-not $p.WaitForExit($TimeoutMin * 60000)) { $p.Kill(); Done 22 "instalator przekroczyl $TimeoutMin min - przerwany (log: $ilog)" }
  Log "Kod wyjscia instalatora: $($p.ExitCode)"
  if (Test-Path $ilog) { Select-String $ilog -Pattern 'PrepareToInstall failed|Installation process succeeded|Caught EAbort' | ForEach-Object { Log "  inno: $($_.Line.Trim())" } }

  $new = [version](Get-Item $exe).VersionInfo.FileVersion
  if ($p.ExitCode -ne 0) { Done 23 "instalator zakonczyl sie kodem $($p.ExitCode), wersja $new (log: $ilog)" }
  if ($new -lt $approved) { Done 24 "po instalacji wersja $new < $approved (log: $ilog)" }
  Done 0 "zaktualizowano $cur -> $new"
}
catch { Done 29 "wyjatek: $($_.Exception.Message)" }
