param([string]$Fb25, [string]$Dane, [string]$Baza, [string]$Haslo)
# Kopia gbak 2.5 (przez service_mgr) -> <BAZA>-fb25.fbk + liczniki wierszy z logu (do porownania po odtworzeniu).
$ErrorActionPreference = 'Stop'
$db = Join-Path $Dane "$Baza.FDB"
$fbk = Join-Path $Dane "$Baza-fb25.fbk"
$log = Join-Path $Dane "$Baza-fb25-gbak.log"
$licz = Join-Path $Dane "$Baza-fb25-liczniki.json"
if (Get-Process klinika -ErrorAction SilentlyContinue) { throw 'Na serwerze dziala KlinikaXP (klinika.exe) - zamknij program' }
$len = (Get-Item -LiteralPath $db).Length
$free = (Get-PSDrive ($Dane.Substring(0, 1))).Free
if ($free -lt ($len * 2 + 3GB)) { throw ('Za malo miejsca: wolne {0:N1} GB, potrzeba ~{1:N1} GB (kopia + baza 3.0)' -f ($free / 1GB), (($len * 2 + 3GB) / 1GB)) }
foreach ($p in $fbk, $log) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
$ErrorActionPreference = 'Continue'
$env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $Haslo
$t = [Diagnostics.Stopwatch]::StartNew()
& (Join-Path $Fb25 'bin\gbak.exe') -b -g -v -se localhost:service_mgr $db $fbk -y $log 2>&1 | Out-Null
$rc = $LASTEXITCODE
Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue
$ErrorActionPreference = 'Stop'
$ok = ($rc -eq 0) -and (Test-Path -LiteralPath $fbk) -and (Select-String -LiteralPath $log -Pattern 'closing file, committing, and finishing' -Quiet)
if (-not $ok) { throw "gbak 2.5 nieudany (kod $rc): $((Get-Content -LiteralPath $log -Tail 4 -ErrorAction SilentlyContinue) -join ' | ')" }
# liczniki: "writing data for table X" ... "N records written" (ostatni licznik tabeli)
$tab = $null; $l = [ordered]@{}
foreach ($w in (Get-Content -LiteralPath $log)) {
  if ($w -match 'writing data for table (\S+)') { $tab = $Matches[1] }
  elseif ($tab -and $w -match '(\d+) records written') { $l[$tab] = [int64]$Matches[1] }
}
$l | ConvertTo-Json -Compress | Out-File -LiteralPath $licz -Encoding ascii
"$(Get-Date -Format s) kopia gbak 2.5: $fbk ($([math]::Round((Get-Item -LiteralPath $fbk).Length / 1MB)) MB, $([int]$t.Elapsed.TotalSeconds) s, tabel $($l.Count))" |
  Out-File -LiteralPath (Join-Path $Dane "$Baza-migracja-fb3.txt") -Append -Encoding utf8
[pscustomobject]@{ fbk = $fbk; mb = [math]::Round((Get-Item -LiteralPath $fbk).Length / 1MB); sekund = [int]$t.Elapsed.TotalSeconds
                   tabel = $l.Count; wierszy = [int64](($l.Values | Measure-Object -Sum).Sum) }
