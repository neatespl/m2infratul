# Serwis bazy KlinikaXP na serwerze Firebird (uruchamiany przez playbooks/fbserwis.yml, WinRM).
# Nie zmienia danych ani struktury: SET STATISTICS INDEX, sweep, kontrola spojnosci online (tylko odczyt).
# Zwraca obiekt z wynikiem; ostrzezenia w .ostrzezenia, bledy w .bledy (playbook decyduje o mailu / czerwonym).
param(
  [string]$Baza, [string]$Dane, [string]$Fb3Dir, [string]$Fb25Dir, [string]$Katalog,
  [string]$Haslo3, [string]$Haslo25, [string]$Tryb, [int]$DzienPelny,
  [int]$TransGodz, [int]$OdstepOst, [int]$WersjeProc, [int]$WzrostProc
)
$ErrorActionPreference = 'Stop'; $Ansible.Changed = $false; $script:strona = 8192
$plik = Join-Path $Dane "$Baza.FDB"
if (-not (Test-Path -LiteralPath $plik)) { throw "Brak pliku bazy: $plik" }

# --- wersja serwera: wg sciezki uruchomionej uslugi Firebird
$svc = Get-CimInstance Win32_Service | Where-Object { $_.Name -like 'FirebirdServer*' -and $_.State -eq 'Running' } | Select-Object -First 1
if (-not $svc) { throw 'Usluga Firebird nie dziala' }
if ($svc.PathName -match 'Firebird_3') { $wersja = '3'; $bin = $Fb3Dir; $haslo = $Haslo3 }
else { $wersja = '2.5'; $bin = $Fb25Dir; $haslo = $Haslo25 }
if (-not $haslo) { throw "Brak hasla SYSDBA w vault dla Firebird $wersja" }
foreach ($n in 'isql.exe', 'gstat.exe', 'gfix.exe', 'fbsvcmgr.exe') {
  if (-not (Test-Path -LiteralPath (Join-Path $bin $n))) { throw "Brak $n w $bin" } }
# dane logowania tylko w zmiennych srodowiska procesu (nie w linii polecen)
$env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $haslo
$dsn = "localhost:$plik"

$pelny = switch ($Tryb) { 'tygodniowy' { $true } 'nocny' { $false } default { [int](Get-Date).DayOfWeek -eq $DzienPelny } }
$w = [ordered]@{ baza = $Baza; serwer = $env:COMPUTERNAME; wersja = $wersja; tryb = $(if ($pelny) { 'tygodniowy' } else { 'nocny' })
  start = (Get-Date).ToString('yyyy-MM-dd HH:mm'); rozmiar_mb = [math]::Round((Get-Item -LiteralPath $plik).Length / 1MB)
  ostrzezenia = @(); bledy = @(); kroki = @() }
if (-not (Test-Path $Katalog)) { New-Item -ItemType Directory -Path $Katalog | Out-Null }

function Uruchom([string]$exe, [string[]]$arg, [string]$wejscie) {
  $o = if ($wejscie) { $wejscie | & (Join-Path $bin $exe) @arg 2>&1 } else { & (Join-Path $bin $exe) @arg 2>&1 }
  [pscustomobject]@{ kod = $LASTEXITCODE; tekst = (($o | ForEach-Object { "$_" }) -join "`n") }
}
function Sql([string]$q) {
  $r = Uruchom 'isql.exe' @('-q', '-nod', $dsn) ("SET HEADING OFF;`n" + $q + "`nEXIT;")
  if ($r.kod -ne 0 -or $r.tekst -match 'Statement failed|SQLSTATE|Dynamic SQL Error') { throw "isql: $($r.tekst)" }
  $r.tekst -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
}
function Naglowek {
  $r = Uruchom 'gstat.exe' @('-h', $plik)
  if ($r.kod -ne 0) { throw "gstat -h: $($r.tekst)" }
  if ($r.tekst -match 'Page size\s+(\d+)') { $script:strona = [int]$Matches[1] }
  $h = @{}
  foreach ($k in @(@('OIT', 'Oldest transaction'), @('OAT', 'Oldest active'), @('OST', 'Oldest snapshot'), @('Next', 'Next transaction'))) {
    if ($r.tekst -match "$($k[1])\s+(\d+)") { $h[$k[0]] = [int64]$Matches[1] } }
  $h
}
function Krok([string]$nazwa, [scriptblock]$b) {
  $t = Get-Date
  try { $x = & $b; $w.kroki += "{0}: OK ({1:N0} s){2}" -f $nazwa, ((Get-Date) - $t).TotalSeconds, $(if ($x) { " - $x" } else { '' }) }
  catch { $w.bledy += "${nazwa}: $($_.Exception.Message)"; $w.kroki += "${nazwa}: BLAD" }
}

# --- 1. transakcje
Krok 'Transakcje' {
  $h = Naglowek; $w.transakcje = $h
  $od = $h.Next - $h.OAT
  if ($od -gt $OdstepOst) { $w.ostrzezenia += "Odstep Next-OAT = $od transakcji (prog $OdstepOst) - jakas transakcja blokuje sprzatanie" }
  $q = "SELECT 'T|' || t.MON`$TRANSACTION_ID || '|' || CAST(t.MON`$TIMESTAMP AS VARCHAR(24)) || '|' || " +
       "COALESCE(TRIM(a.MON`$REMOTE_ADDRESS),'lokalnie') || '|' || COALESCE(TRIM(a.MON`$REMOTE_PROCESS),'') || '|' || " +
       "COALESCE(TRIM(a.MON`$USER),'') FROM MON`$TRANSACTIONS t JOIN MON`$ATTACHMENTS a ON a.MON`$ATTACHMENT_ID = t.MON`$ATTACHMENT_ID " +
       "WHERE t.MON`$TIMESTAMP < DATEADD(-$TransGodz HOUR TO CURRENT_TIMESTAMP) AND a.MON`$ATTACHMENT_ID <> CURRENT_CONNECTION AND a.MON`$SYSTEM_FLAG = 0;"
  $dl = @(Sql $q | Where-Object { $_ -like 'T|*' })
  foreach ($l in $dl) { $p = $l -split '\|'
    $proc = if ("$($p[4])".Trim()) { Split-Path $p[4] -Leaf } else { '(proces nieznany)' }
    $od16 = "$($p[2])"; if ($od16.Length -gt 16) { $od16 = $od16.Substring(0,16) }
    $w.ostrzezenia += "Transakcja $($p[1]) otwarta od $od16 - $($p[3]) $proc ($($p[5]))" }
  $pol = @(Sql "SELECT 'A|' || COUNT(*) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID <> CURRENT_CONNECTION AND MON`$SYSTEM_FLAG = 0;" |
           Where-Object { $_ -like 'A|*' })
  $w.polaczenia = if ($pol) { [int]($pol[0].Substring(2)) } else { 0 }
  "Next-OAT $od, polaczen $($w.polaczenia), dlugich transakcji $($dl.Count)"
}

# --- 2. statystyki indeksow (co noc): tylko odczyt indeksow, nic nie blokuje
Krok 'Statystyki indeksow' {
  $ix = @(Sql "SELECT 'I|' || TRIM(RDB`$INDEX_NAME) FROM RDB`$INDICES WHERE COALESCE(RDB`$SYSTEM_FLAG,0) = 0 AND COALESCE(RDB`$INDEX_INACTIVE,0) = 0;" |
          Where-Object { $_ -like 'I|*' } | ForEach-Object { $_.Substring(2) })
  if (-not $ix.Count) { throw 'brak indeksow' }
  Sql ((($ix | ForEach-Object { "SET STATISTICS INDEX `"$_`";" }) -join "`n") + "`nCOMMIT;") | Out-Null
  $Ansible.Changed = $true
  $nie = @(Sql "SELECT 'N|' || TRIM(RDB`$INDEX_NAME) FROM RDB`$INDICES WHERE COALESCE(RDB`$SYSTEM_FLAG,0) = 0 AND RDB`$INDEX_INACTIVE = 1;" |
           Where-Object { $_ -like 'N|*' } | ForEach-Object { $_.Substring(2) })
  if ($nie.Count) { $w.ostrzezenia += "Nieaktywne indeksy: $($nie -join ', ')" }
  "$($ix.Count) indeksow"
}

if ($pelny) {
  # --- 3. sweep (sprzatanie starych wersji rekordow)
  Krok 'Sweep' {
    $r = Uruchom 'gfix.exe' @('-sweep', $dsn)
    if ($r.kod -ne 0) { throw $r.tekst }
    $Ansible.Changed = $true
    $h = Naglowek; "OIT $($w.transakcje.OIT) -> $($h.OIT)"
  }
  # --- 4. kontrola spojnosci online (fbsvcmgr action_validate: tylko odczyt, bez blokowania uzytkownikow)
  Krok 'Kontrola spojnosci' {
    $r = Uruchom 'fbsvcmgr.exe' @('localhost:service_mgr', 'action_validate', 'dbname', $plik)
    $w.kontrola = $r.tekst
    if ($r.kod -ne 0) { throw "fbsvcmgr: $($r.tekst)" }
    $bl = @($r.tekst -split "`n" | Where-Object { $_ -match '(?i)error|corrupt|wrong|orphan' -and $_ -notmatch '(?i)\b0 errors' })
    if ($bl.Count) { throw "znaleziono problemy: $(($bl | Select-Object -First 5) -join ' | ')" }
    'bez bledow'
  }
  # --- 5. tabele i indeksy (gstat -r): wzrost, stare wersje, slabe indeksy
  Krok 'Tabele i indeksy' {
    $r = Uruchom 'gstat.exe' @('-r', $plik)
    if ($r.kod -ne 0) { throw "gstat -r: $($r.tekst)" }
    $tab = @{}; $ixs = @(); $t = $null; $i = $null
    foreach ($l in ($r.tekst -split "`n")) {
      if ($l -match '^(\S+)\s+\((\d+)\)\s*$') { $t = $Matches[1]; $i = $null; $tab[$t] = [ordered]@{ rekordy = 0; wersje = 0; strony = 0 }; continue }
      if (-not $t) { continue }
      if ($l -match '^\s+Index\s+(\S+)\s+\((\d+)\)') { $i = [ordered]@{ tabela = $t; indeks = $Matches[1]; wezly = 0; max_dup = 0; glebokosc = 0 }; $ixs += $i; continue }
      if ($l -match '(?i)total records:\s*(\d+)') { $tab[$t].rekordy = [int64]$Matches[1] }
      if ($l -match '(?i)total versions:\s*(\d+)') { $tab[$t].wersje = [int64]$Matches[1] }
      if ($l -match '(?i)^\s*Data pages:\s*(\d+)') { $tab[$t].strony = [int64]$Matches[1] }
      if ($i) {
        if ($l -match '(?i)depth:\s*(\d+)') { $i.glebokosc = [int]$Matches[1] }
        if ($l -match '(?i)nodes:\s*(\d+)') { $i.wezly = [int64]$Matches[1] }
        if ($l -match '(?i)max dup:\s*(\d+)') { $i.max_dup = [int64]$Matches[1] }
      }
    }
    # top 10 wg rozmiaru + porownanie z poprzednim tygodniem
    $stanPlik = Join-Path $Katalog "$Baza-tabele.json"
    $stary = if (Test-Path $stanPlik) { Get-Content $stanPlik -Raw | ConvertFrom-Json } else { $null }
    $w.top = @($tab.GetEnumerator() | Sort-Object { $_.Value.strony } -Descending | Select-Object -First 10 | ForEach-Object {
      $p = if ($stary -and $stary.($_.Key)) { [int64]$stary.($_.Key).rekordy } else { $null }
      $wz = if ($p) { [math]::Round(100.0 * ($_.Value.rekordy - $p) / $p, 1) } else { $null }
      if ($wz -ne $null -and $wz -gt $WzrostProc -and ($_.Value.rekordy - $p) -gt 10000) {
        $w.ostrzezenia += "Tabela $($_.Key) urosla w tydzien o $wz% ($p -> $($_.Value.rekordy))" }
      '{0,-24} {1,10:N0} rek. {2,8:N0} MB  wersje {3,8:N0}  tydz. {4}' -f $_.Key, $_.Value.rekordy, ($_.Value.strony * $script:strona / 1MB),
        $_.Value.wersje, $(if ($wz -ne $null) { "$wz%" } else { '-' }) })
    foreach ($e in $tab.GetEnumerator()) {
      if ($e.Value.rekordy -gt 10000 -and $e.Value.wersje -gt $e.Value.rekordy * $WersjeProc / 100) {
        $w.ostrzezenia += "Tabela $($e.Key): $($e.Value.wersje) starych wersji przy $($e.Value.rekordy) rekordach po sweep" } }
    # indeksy bezuzyteczne: na duzej tabeli prawie wszystkie wartosci takie same (zwalniaja zapis, optymalizator ich nie uzyje)
    $w.slabe_indeksy = @($ixs | Where-Object { $_.wezly -gt 50000 -and $_.max_dup -gt 0.9 * $_.wezly -and $_.indeks -notlike 'RDB$*' } |
      ForEach-Object { '{0}.{1}: {2:N0} z {3:N0} wpisow ma te sama wartosc' -f $_.tabela, $_.indeks, $_.max_dup, $_.wezly })
    $w.glebokie_indeksy = @($ixs | Where-Object { $_.glebokosc -gt 3 } | ForEach-Object { "$($_.tabela).$($_.indeks): glebokosc $($_.glebokosc)" })
    $tab | ConvertTo-Json -Depth 3 | Set-Content -Path $stanPlik -Encoding UTF8
    "$($tab.Count) tabel, $($ixs.Count) indeksow"
  }
}

# --- historia (CSV)
$h = try { Naglowek } catch { @{} }
$csv = Join-Path $Katalog "$Baza-historia.csv"
if (-not (Test-Path $csv)) { 'data;tryb;wersja;rozmiar_mb;OIT;OAT;Next;polaczenia;ostrzezenia;bledy' | Set-Content $csv -Encoding UTF8 }
'{0};{1};{2};{3};{4};{5};{6};{7};{8};{9}' -f $w.start, $w.tryb, $wersja, $w.rozmiar_mb, $h.OIT, $h.OAT, $h.Next, $w.polaczenia,
  $w.ostrzezenia.Count, $w.bledy.Count | Add-Content $csv -Encoding UTF8
$w.koniec = (Get-Date).ToString('HH:mm')
Remove-Item Env:ISC_PASSWORD, Env:ISC_USER -ErrorAction SilentlyContinue
[pscustomobject]$w
