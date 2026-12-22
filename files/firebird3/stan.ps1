param([string]$Dane, [string]$Baza, [string]$Fb25, [string]$Fb3)
# Stan serwera przed/po migracji (tylko odczyt).
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
function Get-Ods([string]$p) {
  if (-not (Test-Path -LiteralPath $p)) { return 0 }
  $b = New-Object byte[] 64
  $s = [IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
  try { [void]$s.Read($b, 0, 64) } finally { $s.Close() }
  [int]([BitConverter]::ToUInt16($b, 18) -band 0x7FFF)
}
$db = Join-Path $Dane "$Baza.FDB"
$k = Get-Process klinika -ErrorAction SilentlyContinue
$fb3exe = Join-Path $Fb3 'firebird.exe'
[pscustomobject]@{
  komputer      = $env:COMPUTERNAME
  fb25_serwer   = Test-Path -LiteralPath (Join-Path $Fb25 'bin\fbserver.exe')
  fb3           = Test-Path -LiteralPath $fb3exe
  fb3_wersja    = $(if (Test-Path -LiteralPath $fb3exe) { (Get-Item -LiteralPath $fb3exe).VersionInfo.FileVersion } else { '' })
  uslugi        = @(Get-Service *Firebird* -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ', '
  ods_baza      = Get-Ods $db
  ods_baza25    = Get-Ods (Join-Path $Dane "$Baza-fb25.FDB")
  fbk25         = Test-Path -LiteralPath (Join-Path $Dane "$Baza-fb25.fbk")
  ods_vetcode   = Get-Ods (Join-Path $Dane 'vetcode.fdb')
  ods_vetcode3  = Get-Ods (Join-Path $Dane 'vetcode3.fdb')
  baza_mb       = $(if (Test-Path -LiteralPath $db) { [math]::Round((Get-Item -LiteralPath $db).Length / 1MB) } else { 0 })
  wolne_gb      = [math]::Round((Get-PSDrive ($Dane.Substring(0, 1))).Free / 1GB, 1)
  klinika       = @($k | ForEach-Object { $_.Id }) -join ','
}
