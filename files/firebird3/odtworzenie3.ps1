param([string]$Fb3, [string]$Dane, [string]$Baza, [string]$Haslo, [int]$Strona)
# Odtworzenie bazy w Firebird 3 (gbak 3.0 z kopii 2.5), porownanie liczby wierszy, vetcode dla FB3,
# wyzwalacz: haslo serwisowe (Legacy) tylko lokalnie na serwerze.
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
$db = Join-Path $Dane "$Baza.FDB"
$fbk = Join-Path $Dane "$Baza-fb25.fbk"
$licz = Join-Path $Dane "$Baza-fb25-liczniki.json"
$rlog = Join-Path $Dane "$Baza-fb3-odtworzenie.log"
$dziennik = Join-Path $Dane "$Baza-migracja-fb3.txt"
function Write-Dziennik([string]$m) { "$(Get-Date -Format s) $m" | Out-File -LiteralPath $dziennik -Append -Encoding utf8 }
function Get-Ods([string]$p) {
  if (-not (Test-Path -LiteralPath $p)) { return 0 }
  $b = New-Object byte[] 64; $s = [IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
  try { [void]$s.Read($b, 0, 64) } finally { $s.Close() }
  [int]([BitConverter]::ToUInt16($b, 18) -band 0x7FFF)
}
function Invoke-FbSql([string]$Conn, [string]$Sql) {
  $ErrorActionPreference = 'Continue'
  $f = [IO.Path]::GetTempFileName(); [IO.File]::WriteAllText($f, "SET HEADING OFF;`n$Sql`n")
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $Haslo
  try { $o = & (Join-Path $Fb3 'isql.exe') -q -i $f $Conn 2>&1 | ForEach-Object { "$_" } }
  finally { Remove-Item $f -Force -ErrorAction SilentlyContinue; Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  @($o | Where-Object { $_ -match '\S' } | ForEach-Object { ($_ -replace '\s{2,}', ' ').Trim() })
}
function Assert-Ok($lines, [string]$co) { $b = @($lines | Where-Object { $_ -match 'Statement failed|SQLSTATE|Unable to complete' }); if ($b) { throw "$co : $(($b | Select-Object -First 4) -join ' ')" } }
$wynik = [ordered]@{ odtworzono = $false; sekund = 0; tabel = 0; wierszy = 0; vetcode = ''; wyzwalacz = '' }

# 1. odtworzenie (pomijane, gdy baza 3.0 juz jest)
$ods = Get-Ods $db
if ($ods -eq 11) { throw "$db jest nadal w formacie 2.5 - najpierw krok instalacji" }
if ($ods -eq 0) {
  if (-not (Test-Path -LiteralPath $fbk)) { throw "Brak kopii $fbk" }
  Remove-Item -LiteralPath $rlog -Force -ErrorAction SilentlyContinue
  $ErrorActionPreference = 'Continue'
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $Haslo
  $t = [Diagnostics.Stopwatch]::StartNew()
  & (Join-Path $Fb3 'gbak.exe') -c -v -p $Strona -se localhost:service_mgr $fbk $db -y $rlog 2>&1 | Out-Null
  $rc = $LASTEXITCODE
  Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue
  $ErrorActionPreference = 'Stop'
  $wynik.sekund = [int]$t.Elapsed.TotalSeconds
  if ($rc -ne 0 -or (Get-Ods $db) -ne 12) {
    $ogon = (Get-Content -LiteralPath $rlog -Tail 6 -ErrorAction SilentlyContinue) -join ' | '
    if (Test-Path -LiteralPath $db) { Rename-Item -LiteralPath $db -NewName "$Baza-NIEUDANE-$(Get-Date -Format yyyyMMddHHmm).FDB" }
    throw "Odtworzenie gbak 3.0 nieudane (kod $rc): $ogon"
  }
  $wynik.odtworzono = $true; $Ansible.Changed = $true
  Write-Dziennik "odtworzenie gbak 3.0: $db ($($wynik.sekund) s)"
}

# 2. liczba wierszy: kopia 2.5 vs odtworzenie (log gbak, ostatni licznik tabeli)
if (Test-Path -LiteralPath $rlog) {
  $przed = Get-Content -LiteralPath $licz -Raw | ConvertFrom-Json
  $tab = $null; $po = @{}
  foreach ($w in (Get-Content -LiteralPath $rlog)) {
    if ($w -match 'restoring data for table (\S+)') { $tab = $Matches[1] }
    elseif ($tab -and $w -match '(\d+) records restored') { $po[$tab] = [int64]$Matches[1] }
  }
  $roznice = @(foreach ($p in $przed.PSObject.Properties) { $n = [int64]$(if ($po.ContainsKey($p.Name)) { $po[$p.Name] } else { 0 }); if ($n -ne [int64]$p.Value) { "$($p.Name): $($p.Value) -> $n" } })
  if ($roznice) { throw "Liczba wierszy po odtworzeniu sie rozni: $($roznice -join '; ')" }
  $wynik.tabel = @($przed.PSObject.Properties).Count
  $wynik.wierszy = [int64](($przed.PSObject.Properties | ForEach-Object { [int64]$_.Value } | Measure-Object -Sum).Sum)
}
$n = Invoke-FbSql "localhost:$db" "SELECT 'I|'||COUNT(*) FROM RDB`$INDICES WHERE RDB`$INDEX_INACTIVE = 1;"
Assert-Ok $n 'indeksy'
$ni = [int](($n | Where-Object { $_ -like 'I|*' }) -replace '^I\|', '')
if ($ni -gt 0) { throw "Po odtworzeniu $ni nieaktywnych indeksow" }

# 3. vetcode dla FB3 (dostarczony z KlinikaXP jako vetcode3.fdb)
$v = Join-Path $Dane 'vetcode.fdb'; $v3 = Join-Path $Dane 'vetcode3.fdb'; $v25 = Join-Path $Dane 'vetcode-fb25.FDB'
if ((Get-Ods $v) -ne 12) {
  if ((Get-Ods $v3) -ne 12) { throw "Brak vetcode3.fdb (format FB3) w $Dane - zainstaluj aktualna KlinikaXP" }
  if ((Get-Ods $v) -eq 11) { Rename-Item -LiteralPath $v -NewName 'vetcode-fb25.FDB' }
  Copy-Item -LiteralPath $v3 -Destination $v
  if (Test-Path -LiteralPath $v25) { Get-Acl -LiteralPath $v25 | Set-Acl -LiteralPath $v }
  $wynik.vetcode = 'vetcode.fdb = kopia vetcode3.fdb'; $Ansible.Changed = $true
  Write-Dziennik 'vetcode.fdb = kopia vetcode3.fdb (FB3), stary jako vetcode-fb25.FDB'
} else { $wynik.vetcode = 'juz FB3' }

# 4. wyzwalacz: logowanie haslem serwisowym (Legacy_Auth) tylko z serwera
$jest = Invoke-FbSql "localhost:$db" "SELECT 'W|'||COUNT(*) FROM RDB`$TRIGGERS WHERE RDB`$TRIGGER_NAME = 'M2_LEGACY_TYLKO_LOKALNIE' AND RDB`$TRIGGER_INACTIVE = 0;"
Assert-Ok $jest 'wyzwalacz - odczyt'
if ([int](($jest | Where-Object { $_ -like 'W|*' }) -replace '^W\|', '') -eq 0) {
  $ddl = @'
SET TERM ^ ;
CREATE OR ALTER EXCEPTION M2_HASLO_SERWISOWE 'Logowanie haslem serwisowym dozwolone tylko na serwerze bazy'^
CREATE OR ALTER TRIGGER M2_LEGACY_TYLKO_LOKALNIE ACTIVE ON CONNECT POSITION 0 AS
DECLARE M VARCHAR(255); DECLARE A VARCHAR(255);
BEGIN
  SELECT MON$AUTH_METHOD, MON$REMOTE_ADDRESS FROM MON$ATTACHMENTS WHERE MON$ATTACHMENT_ID = CURRENT_CONNECTION INTO :M, :A;
  IF (M = 'Legacy_Auth' AND A IS NOT NULL AND NOT (A STARTING WITH '127.0.0.1/' OR A STARTING WITH '::1/' OR A STARTING WITH '::ffff:127.0.0.1/')) THEN
    EXCEPTION M2_HASLO_SERWISOWE;
END^
SET TERM ; ^
COMMIT;
'@
  $o = Invoke-FbSql "localhost:$db" $ddl
  Assert-Ok $o 'wyzwalacz - tworzenie'
  $wynik.wyzwalacz = 'utworzony'; $Ansible.Changed = $true
  Write-Dziennik 'wyzwalacz M2_LEGACY_TYLKO_LOKALNIE (haslo serwisowe tylko na serwerze)'
} else { $wynik.wyzwalacz = 'juz jest' }
[pscustomobject]$wynik
