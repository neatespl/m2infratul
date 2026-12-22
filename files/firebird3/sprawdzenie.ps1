param([string]$Fb3, [string]$Dane, [string]$Baza, [string]$Haslo, [string]$HasloSerwisowe, [string]$Wersja, [int]$CacheStrony)
# Sprawdzenie serwera po migracji (te same proby co w tescie recznym 2026-12-21). Kazda niezgodnosc = blad zadania.
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
$db = Join-Path $Dane "$Baza.FDB"
$isql = Join-Path $Fb3 'isql.exe'; $gbak = Join-Path $Fb3 'gbak.exe'
$ip = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } | Select-Object -First 1).IPv4Address.IPAddress
function Invoke-Q([string]$Conn, [string]$H, [string]$Sql) {
  $ErrorActionPreference = 'Continue'
  $f = [IO.Path]::GetTempFileName(); [IO.File]::WriteAllText($f, "SET HEADING OFF;`n$Sql`n")
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $H
  try { $o = & $isql -q -i $f $Conn 2>&1 | ForEach-Object { "$_" } }
  finally { Remove-Item $f -Force -ErrorAction SilentlyContinue; Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  $r = @($o | Where-Object { $_ -match '\S' } | ForEach-Object { ($_ -replace '\s{2,}', ' ').Trim() })
  $ok = @($r | Where-Object { $_ -like 'R|*' } | ForEach-Object { $_ -replace '^R\|', '' })
  if ($ok) { $ok -join ' ' } else { 'BLAD: ' + (($r | Where-Object { $_ -notmatch '^(Statement failed|After line|-At |At line)' } | Select-Object -First 2) -join ' ') }
}
$me = "SELECT 'R|'||TRIM(MON`$AUTH_METHOD) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID = CURRENT_CONNECTION;"
function Invoke-Svc([string]$Host_, [string]$H) {
  $ErrorActionPreference = 'Continue'
  $o = Join-Path $env:TEMP "m2-fb3-test-$([guid]::NewGuid().ToString('N')).fbk"
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $H
  try { $r = & $gbak -b -m -se "${Host_}:service_mgr" $db $o 2>&1 | ForEach-Object { "$_" }; $rc = $LASTEXITCODE }
  finally { Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  $ok = ($rc -eq 0) -and (Test-Path -LiteralPath $o); Remove-Item -LiteralPath $o -Force -ErrorAction SilentlyContinue
  if ($ok) { 'OK' } else { 'ODRZUCONA: ' + (($r | Where-Object { $_ -match 'ERROR|M2_' } | Select-Object -First 2) -join ' ') }
}
$t = New-Object System.Collections.ArrayList
function Add-Test([string]$Nazwa, [string]$Ocz, [string]$Wynik, [bool]$Ok) { [void]$t.Add([pscustomobject]@{ test = $Nazwa; oczekiwane = $Ocz; wynik = $Wynik; ok = $Ok }) }

$s = Get-Service FirebirdServerDefaultInstance -ErrorAction SilentlyContinue
Add-Test 'usluga Firebird' 'Running, Automatic' "$($s.Status), $($s.StartType)" ($s -and $s.Status -eq 'Running' -and "$($s.StartType)" -eq 'Automatic')
$v = (Get-Item -LiteralPath (Join-Path $Fb3 'firebird.exe')).VersionInfo.FileVersion
Add-Test 'wersja serwera' $Wersja $v ($v -like "*$Wersja*")
$fb25 = Test-Path 'C:\Program Files (x86)\Firebird\Firebird_2_5\bin\fbserver.exe'
Add-Test 'Firebird 2.5 usuniety' 'brak' $(if ($fb25) { 'JEST' } else { 'brak' }) (-not $fb25)
$port = @(Get-NetTCPConnection -State Listen -LocalPort 3050 -ErrorAction SilentlyContinue).Count -gt 0
Add-Test 'port 3050' 'nasluch' $(if ($port) { 'nasluch' } else { 'BRAK' }) $port
$k32 = 'C:\Windows\SysWOW64\gds32.dll'
$kv = $(if (Test-Path $k32) { (Get-Item $k32).VersionInfo.FileVersion } else { 'BRAK' })
Add-Test 'klient 32-bit gds32.dll (KlinikaXP)' $Wersja $kv ($kv -like "*$Wersja*")

$r = Invoke-Q "localhost:$db" $Haslo "SELECT 'R|'||MON`$ODS_MAJOR||'.'||MON`$ODS_MINOR||' strona '||MON`$PAGE_SIZE||' cache '||MON`$PAGE_BUFFERS FROM MON`$DATABASE;"
Add-Test "baza $Baza.FDB" "12.0, cache $CacheStrony" $r ($r -like '12.0 *' -and $r -like "* cache $CacheStrony")
$r = Invoke-Q "localhost:$db" $Haslo "SELECT 'R|'||COUNT(*) FROM RDB`$INDICES WHERE RDB`$INDEX_INACTIVE = 1;"
Add-Test 'nieaktywne indeksy' '0' $r ($r -eq '0')
$r = Invoke-Q "localhost:$db" $Haslo "SELECT 'R|'||COUNT(*) FROM RDB`$TRIGGERS WHERE RDB`$TRIGGER_NAME = 'M2_LEGACY_TYLKO_LOKALNIE' AND RDB`$TRIGGER_INACTIVE = 0;"
Add-Test 'wyzwalacz M2_LEGACY_TYLKO_LOKALNIE' '1' $r ($r -eq '1')
$r = Invoke-Q "localhost:$(Join-Path $Dane 'vetcode.fdb')" $Haslo "SELECT 'R|'||MON`$ODS_MAJOR||'.'||MON`$ODS_MINOR FROM MON`$DATABASE;"
Add-Test 'vetcode.fdb' '12.0' $r ($r -eq '12.0')

$r = Invoke-Q "localhost:$db" $Haslo $me;            Add-Test 'silne haslo na serwerze' 'Srp' $r ($r -eq 'Srp')
$r = Invoke-Q "${ip}:$db" $Haslo $me;                Add-Test "silne haslo przez siec ($ip)" 'Srp' $r ($r -eq 'Srp')
$r = Invoke-Q "localhost:$db" $HasloSerwisowe $me;   Add-Test 'haslo serwisowe na serwerze' 'Legacy_Auth' $r ($r -eq 'Legacy_Auth')
$r = Invoke-Q "${ip}:$db" $HasloSerwisowe $me;       Add-Test "haslo serwisowe przez siec ($ip)" 'odrzucone' $r ($r -like 'BLAD*')
$r = Invoke-Q "localhost:$db" ('zle-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) $me
Add-Test 'zle haslo' 'odrzucone' $r ($r -like 'BLAD*')
$r = Invoke-Svc 'localhost' $HasloSerwisowe;         Add-Test 'kopia przez usluge na serwerze (jak KlinikaXP)' 'OK' $r ($r -eq 'OK')
$r = Invoke-Svc $ip $HasloSerwisowe;                 Add-Test "kopia przez usluge przez siec ($ip)" 'odrzucona' $r ($r -like 'ODRZUCONA*')

$zle = @($t | Where-Object { -not $_.ok })
if ($zle) { $Ansible.Failed = $true; $Ansible.Result = @{ testy = @($t); bledy = @($zle | ForEach-Object { "$($_.test): oczekiwano $($_.oczekiwane), jest $($_.wynik)" }) }; return }
$Ansible.Result = @{ testy = @($t); bledy = @() }
