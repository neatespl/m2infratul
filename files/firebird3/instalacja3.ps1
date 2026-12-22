param([string]$Fb25, [string]$Fb3, [string]$Dane, [string]$Baza, [string]$Instalator, [string]$Sha256,
      [string]$HasloNowe, [string]$HasloSerwisowe, [int]$CacheStrony, [string[]]$Sieci)
# Wymiana serwera: stop + odinstalowanie Firebird 2.5, instalacja 3.0.14 x64 (jak BRI: haslo masterkey,
# klient takze jako gds32.dll), cache, SYSDBA (Srp = silne, Legacy = haslo serwisowe programu), zapora.
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
$dziennik = Join-Path $Dane "$Baza-migracja-fb3.txt"
function Write-Dziennik([string]$m) { "$(Get-Date -Format s) $m" | Out-File -LiteralPath $dziennik -Append -Encoding utf8 }
function Get-Ods([string]$p) {
  if (-not (Test-Path -LiteralPath $p)) { return 0 }
  $b = New-Object byte[] 64; $s = [IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
  try { [void]$s.Read($b, 0, 64) } finally { $s.Close() }
  [int]([BitConverter]::ToUInt16($b, 18) -band 0x7FFF)
}
$kroki = New-Object System.Collections.ArrayList
$fbexe = Join-Path $Fb3 'firebird.exe'

if (-not (Test-Path -LiteralPath $fbexe)) {
  if ((Get-FileHash -LiteralPath $Instalator -Algorithm SHA256).Hash -ne $Sha256.ToUpper()) { throw 'Zla suma SHA-256 instalatora' }
  if (Get-Process klinika -ErrorAction SilentlyContinue) { throw 'Na serwerze dziala KlinikaXP - zamknij program' }
  # 1. stop 2.5 (zatrzymanie Guardiana zatrzymuje tez serwer)
  foreach ($s in 'FirebirdGuardianDefaultInstance', 'FirebirdServerDefaultInstance') {
    try { Stop-Service $s -Force -ErrorAction Stop } catch { } }
  Start-Sleep 5
  $sv = Get-Service FirebirdServerDefaultInstance -ErrorAction SilentlyContinue
  if ($sv -and $sv.Status -ne 'Stopped') { throw 'Firebird 2.5 nie zatrzymal sie' }
  # 2. bazy 2.5 zostaja pod nowa nazwa (kopia fizyczna)
  foreach ($n in @("$Baza", 'vetcode')) {
    $src = Join-Path $Dane "$n.FDB"; $dst = Join-Path $Dane "$n-fb25.FDB"
    if ((Get-Ods $src) -eq 11) {
      if (Test-Path -LiteralPath $dst) { throw "Juz istnieje $dst - sprawdz recznie" }
      Rename-Item -LiteralPath $src -NewName (Split-Path $dst -Leaf); [void]$kroki.Add("$n.FDB -> $(Split-Path $dst -Leaf)") }
  }
  # 3. odinstalowanie 2.5
  $u = Get-ChildItem -LiteralPath $Fb25 -Filter 'unins*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($u) {
    $p = Start-Process $u.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -Wait -PassThru
    [void]$kroki.Add("deinstalacja 2.5: kod $($p.ExitCode)"); Start-Sleep 3 }
  # 4. instalacja 3.0.14 x64 (haslo poczatkowe = jak u BRI)
  $ilog = Join-Path (Split-Path $Instalator) 'instalacja-serwer.log'
  $a = '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', '/NOICONS',
       '/COMPONENTS="ServerComponent,DevAdminComponent,ClientComponent"',
       '/TASKS="UseSuperServerTask,UseServiceTask,AutoStartTask,CopyFbClientToSysTask,CopyFbClientAsGds32Task,EnableLegacyClientAuth"',
       "/SYSDBAPASSWORD=`"$HasloSerwisowe`"", "/LOG=`"$ilog`""
  $p = Start-Process $Instalator -ArgumentList $a -Wait -PassThru
  if (-not (Test-Path -LiteralPath $fbexe)) { throw "Instalacja Firebird 3 nieudana (kod $($p.ExitCode)), log: $ilog" }
  [void]$kroki.Add("instalacja 3.0.14 x64: kod $($p.ExitCode)"); $Ansible.Changed = $true
  Write-Dziennik "Firebird 2.5 odinstalowany, 3.0.14 x64 zainstalowany ($($kroki -join '; '))"
}

# 5. pamiec podreczna (firebird.conf)
$conf = Join-Path $Fb3 'firebird.conf'
$c = Get-Content -LiteralPath $conf
$aktywne = @($c | Where-Object { $_ -match '^\s*DefaultDbCachePages\s*=' })
if ($aktywne.Count -ne 1 -or $aktywne[0] -notmatch "=\s*$CacheStrony\s*$") {
  if (-not (Test-Path -LiteralPath "$conf.przed-m2")) { Copy-Item -LiteralPath $conf -Destination "$conf.przed-m2" }
  $c = $c | ForEach-Object { if ($_ -match '^\s*DefaultDbCachePages\s*=') { "#$_" } else { $_ } }
  $c += "", "# M2 (m2infratul firebird3-migracja): cache bazy, serwer 64-bit", "DefaultDbCachePages = $CacheStrony"
  Set-Content -LiteralPath $conf -Value $c -Encoding ascii
  Restart-Service FirebirdServerDefaultInstance -Force; Start-Sleep 3
  [void]$kroki.Add("DefaultDbCachePages = $CacheStrony"); $Ansible.Changed = $true
}
if ((Get-Service FirebirdServerDefaultInstance).Status -ne 'Running') { Start-Service FirebirdServerDefaultInstance; Start-Sleep 3 }

# 6. SYSDBA: Srp = silne haslo (GPO / data.ini), Legacy = haslo serwisowe zaszyte w KlinikaXP
$isql = Join-Path $Fb3 'isql.exe'
function Test-Login([string]$h) {
  $ErrorActionPreference = 'Continue'
  $f = [IO.Path]::GetTempFileName(); [IO.File]::WriteAllText($f, "SET HEADING OFF;`nSELECT 'OK|'||TRIM(MON`$AUTH_METHOD) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID = CURRENT_CONNECTION;`n")
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $h
  try { $o = & $isql -q -i $f 'localhost:employee' 2>&1 | ForEach-Object { "$_" } } finally { Remove-Item $f -Force; Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  (($o | Where-Object { $_ -match '^OK\|' } | Select-Object -First 1) -replace '^OK\|', '').Trim()
}
$srp = Test-Login $HasloNowe
if ($srp -ne 'Srp') {
  $q = { param($s) $s -replace "'", "''" }
  $sql = "CREATE OR ALTER USER SYSDBA PASSWORD '$(& $q $HasloNowe)' USING PLUGIN Srp;`nCREATE OR ALTER USER SYSDBA PASSWORD '$(& $q $HasloSerwisowe)' USING PLUGIN Legacy_UserManager;`nCOMMIT;`n"
  $f = [IO.Path]::GetTempFileName(); [IO.File]::WriteAllText($f, $sql)
  $ErrorActionPreference = 'Continue'
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $HasloSerwisowe
  try { $o = & $isql -q -i $f 'localhost:employee' 2>&1 | ForEach-Object { "$_" } } finally { Remove-Item $f -Force; Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  $ErrorActionPreference = 'Stop'
  if (@($o | Where-Object { $_ -match 'Statement failed|SQLSTATE' }).Count) { throw "Ustawienie hasel SYSDBA nieudane: $(($o | Select-Object -First 3) -join ' ')" }
  if ((Test-Login $HasloNowe) -ne 'Srp') { throw 'Po zmianie silne haslo SYSDBA nie dziala (Srp)' }
  [void]$kroki.Add('SYSDBA: Srp = silne haslo, Legacy = haslo serwisowe'); $Ansible.Changed = $true
  Write-Dziennik 'SYSDBA: Srp = silne haslo (GPO), Legacy_UserManager = haslo serwisowe KlinikaXP'
}

# 7. zapora: firebird.exe tylko z sieci kliniki
$rn = 'Firebird 3.0 (M2)'
$r = Get-NetFirewallRule -DisplayName $rn -ErrorAction SilentlyContinue
if (-not $r) {
  New-NetFirewallRule -DisplayName $rn -Direction Inbound -Action Allow -Program $fbexe -RemoteAddress $Sieci -Profile Domain, Private | Out-Null
  [void]$kroki.Add("zapora: $rn"); $Ansible.Changed = $true
}
[pscustomobject]@{ kroki = @($kroki); wersja = (Get-Item -LiteralPath $fbexe).VersionInfo.FileVersion }
