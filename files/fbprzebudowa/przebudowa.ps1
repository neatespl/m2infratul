param([string]$Bin, [string]$Dane, [string]$Baza, [string]$Haslo, [string]$Tryb)
# JEDNORAZOWE 26.12.2026 (Radiowa, Firebird 2.5 - wersja bez zmian): przebudowa bazy kopia gbak -> odtworzenie
# (odbudowa indeksow - martwy wpis w PK WIZLABM blokuje naglowek Fado) + naglowek WIZLABM wizyty Fado 10316044.
# Stara baza zostaje obok jako <BAZA>-przed-przebudowa-<czas>.FDB (w trybie shutdown), kopia .fbk w katalogu Data.
# Tryb: sprawdz (tylko odczyt) | przebuduj
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
$isql = Join-Path $Bin 'isql.exe'; $gbak = Join-Path $Bin 'gbak.exe'; $gfix = Join-Path $Bin 'gfix.exe'; $gstat = Join-Path $Bin 'gstat.exe'
$ts = Get-Date -Format 'yyyyMMdd-HHmm'
$db = Join-Path $Dane "$Baza.FDB"
$nowa = Join-Path $Dane "$Baza-nowa-$ts.FDB"
$stara = Join-Path $Dane "$Baza-przed-przebudowa-$ts.FDB"
$fbk = Join-Path $Dane "$Baza-przebudowa-$ts.fbk"
$dziennik = Join-Path $Dane "$Baza-przebudowa-20261226.txt"
function Write-Dziennik([string]$m) { "$(Get-Date -Format s) $m" | Out-File -LiteralPath $dziennik -Append -Encoding utf8 }
function Invoke-Fb([string]$Exe, [string[]]$A) {
  $ErrorActionPreference = 'Continue'
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $Haslo
  try { $o = & $Exe @A 2>&1 | ForEach-Object { "$_" }; $script:rc = $LASTEXITCODE }
  finally { Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  @($o | Where-Object { $_ -match '\S' } | ForEach-Object { ($_ -replace '\s{2,}', ' ').Trim() })
}
function Invoke-FbSql([string]$Plik, [string]$Sql) {
  $f = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($f, "SET HEADING OFF;`n$Sql`n")
  try { Invoke-Fb $isql @('-q', '-i', $f, "localhost:$Plik") } finally { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}
function Assert-Ok($lines, [string]$co) { $b = @($lines | Where-Object { $_ -match 'Statement failed|SQLSTATE|Unable to complete|violation|error|shutdown' }); if ($b) { throw "$co : $(($b | Select-Object -First 4) -join ' ')" } }
function Get-Val($lines, [string]$tag) { (($lines | Where-Object { $_ -like "$tag|*" } | Select-Object -First 1) -replace "^$([regex]::Escape($tag))\|", '') }
$SqlStan = @"
SELECT 'V|'||RDB`$GET_CONTEXT('SYSTEM','ENGINE_VERSION') FROM RDB`$DATABASE;
SELECT 'S|'||MON`$SHUTDOWN_MODE||' strona '||MON`$PAGE_SIZE||' ODS '||MON`$ODS_MAJOR||'.'||MON`$ODS_MINOR||' FW '||MON`$FORCED_WRITES||' sweep '||MON`$SWEEP_INTERVAL||' dialekt '||MON`$SQL_DIALECT FROM MON`$DATABASE;
SELECT 'P|'||COUNT(*) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;
SELECT 'H|'||COALESCE(LIST(DISTINCT COALESCE(MON`$REMOTE_ADDRESS,'lokalnie')||' '||COALESCE(MON`$REMOTE_PROCESS,'?'),'; '),'-') FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;
SELECT 'M|'||COUNT(*) FROM WIZLABM WHERE WIZ_ID+0 = 10316044;
SELECT 'Z|'||COUNT(*) FROM WIZYTY WHERE WIZ_ID = 10316044;
SELECT 'B|'||COUNT(*) FROM WIZLABD WHERE WIZ_ID = 10316044;
SELECT 'L|'||COALESCE(SUM(C-1),0) FROM (SELECT COUNT(*) C FROM LOG GROUP BY REC_ID+0 HAVING COUNT(*)>1);
SELECT 'D|'||COUNT(*) FROM (SELECT AUTONR+0 A FROM WIZLABD GROUP BY 1 HAVING COUNT(*)>1);
"@
$SqlLicz = @"
SET TERM ^ ;
EXECUTE BLOCK RETURNS (W VARCHAR(120)) AS
DECLARE T VARCHAR(63); DECLARE N BIGINT;
BEGIN
  FOR SELECT TRIM(RDB`$RELATION_NAME) FROM RDB`$RELATIONS WHERE COALESCE(RDB`$SYSTEM_FLAG,0)=0 AND RDB`$VIEW_BLR IS NULL ORDER BY 1 INTO :T DO
  BEGIN EXECUTE STATEMENT 'SELECT COUNT(*) FROM "'||T||'"' INTO :N; W = 'T|'||T||'|'||N; SUSPEND; END
END^
SET TERM ; ^
"@
function Get-Liczby([string]$Plik) {
  $o = Invoke-FbSql $Plik $SqlLicz; Assert-Ok $o "liczenie wierszy $Plik"
  $h = [ordered]@{}; foreach ($l in @($o | Where-Object { $_ -like 'T|*' })) { $p = $l -split '\|'; $h[$p[1]] = [int64]$p[2] }
  if ($h.Count -lt 10) { throw "liczenie wierszy $Plik : tylko $($h.Count) tabel" }; $h
}

$s = Invoke-FbSql $db $SqlStan; Assert-Ok $s 'stan'
$len = (Get-Item -LiteralPath $db).Length; $free = (Get-PSDrive ($Dane.Substring(0, 1))).Free
$wynik = [ordered]@{ tryb = $Tryb; wersja = (Get-Val $s 'V'); baza_GB = [math]::Round($len / 1GB, 2); wolne_GB = [math]::Round($free / 1GB, 1)
  parametry = (Get-Val $s 'S'); polaczenia = [int](Get-Val $s 'P'); skad = (Get-Val $s 'H'); fado_naglowek = [int](Get-Val $s 'M')
  fado_wizyta = [int](Get-Val $s 'Z'); fado_wyniki = [int](Get-Val $s 'B'); log_dup = (Get-Val $s 'L'); wizlabd_dup = (Get-Val $s 'D'); kroki = @() }
if ($Tryb -ne 'przebuduj') { [pscustomobject]$wynik; return }

# --- warunki
if ((Get-Date -Format 'HH:mm') -lt '20:30') { throw 'Przed 20:30 nie przebudowuje' }
if ($wynik.fado_wizyta -ne 1) { throw 'Brak wizyty Fado (WIZYTY 10316044) - przerywam' }
if ($free -lt (2 * $len + 3GB)) { throw ('Za malo miejsca: wolne {0:N1} GB, potrzeba {1:N1} GB' -f ($free / 1GB), ((2 * $len + 3GB) / 1GB)) }
$proc = @(Get-Process | Where-Object { $_.Path -like 'C:\BRI\*' })
if ($proc) { $proc | Stop-Process -Force; Start-Sleep -Seconds 10; $wynik.kroki += "zamknieto KlinikaXP na serwerze ($($proc.Count) proc.)" }
$s = Invoke-FbSql $db $SqlStan; Assert-Ok $s 'stan 2'
if ([int](Get-Val $s 'P') -gt 0) { throw "Baza ma polaczenia: $(Get-Val $s 'H') - przerywam bez zmian" }

$zamien = $false
try {
  # --- wylaczenie bazy dla innych (tylko jedno polaczenie SYSDBA)
  $o = Invoke-Fb $gfix @('-shut', 'single', '-force', '0', "localhost:$db"); if ($rc -ne 0) { throw "gfix -shut: $($o -join ' ')" }
  Write-Dziennik "baza $db -> shutdown single"; $wynik.kroki += 'baza wylaczona dla uzytkownikow (shutdown single)'
  $przed = Get-Liczby $db

  # --- kopia
  $t = [Diagnostics.Stopwatch]::StartNew()
  $o = Invoke-Fb $gbak @('-b', '-v', '-se', 'localhost:service_mgr', $db, $fbk, '-y', "$fbk.log")
  if ($rc -ne 0 -or -not (Select-String -LiteralPath "$fbk.log" -Pattern 'closing file, committing, and finishing' -Quiet)) { throw "gbak -b (kod $rc): $((Get-Content "$fbk.log" -Tail 3 -ErrorAction SilentlyContinue) -join ' | ')" }
  $wynik.kroki += "kopia $fbk ($([math]::Round((Get-Item $fbk).Length / 1MB)) MB, $([int]$t.Elapsed.TotalSeconds) s)"; Write-Dziennik $wynik.kroki[-1]

  # --- odtworzenie do nowego pliku (indeksy budowane od nowa)
  $t.Restart()
  $o = Invoke-Fb $gbak @('-c', '-v', '-se', 'localhost:service_mgr', $fbk, $nowa, '-y', "$nowa.log")
  if ($rc -ne 0 -or -not (Select-String -LiteralPath "$nowa.log" -Pattern 'finishing, closing, and going home' -Quiet)) { throw "gbak -c (kod $rc): $((Get-Content "$nowa.log" -Tail 3 -ErrorAction SilentlyContinue) -join ' | ')" }
  $wynik.kroki += "odtworzenie $nowa ($([int]$t.Elapsed.TotalSeconds) s)"; Write-Dziennik $wynik.kroki[-1]
  $a = Invoke-FbSql $nowa "SELECT 'S|'||MON`$SHUTDOWN_MODE FROM MON`$DATABASE;"
  if ((Get-Val $a 'S') -ne '0') { $o = Invoke-Fb $gfix @('-online', 'normal', "localhost:$nowa"); if ($rc -ne 0) { throw "gfix -online nowa: $($o -join ' ')" } }

  # --- naglowek Fado w nowej bazie
  $i = Invoke-FbSql $nowa @"
INSERT INTO WIZLABM (WIZ_ID, CUST_ID, ANI_ID, DATA, GODZ, DOCTOR_ID, SCHEME1, SCHEME2, SCHEME3, CUST_INFORMED, SCH_NOTE2, SCH_NOTE3)
SELECT w.WIZ_ID, w.CUST_ID, w.ANI_ID, w.DATA, w."HOUR", w.DOCTOR_ID, 0, 10000003, 19364, 'F',
 (SELECT NAZWA_BAD FROM LABSCHM WHERE SCHEME_ID=10000003), (SELECT NAZWA_BAD FROM LABSCHM WHERE SCHEME_ID=19364)
FROM WIZYTY w WHERE w.WIZ_ID=10316044 AND NOT EXISTS (SELECT 1 FROM WIZLABM m WHERE m.WIZ_ID+0=10316044);
COMMIT;
"@
  Assert-Ok $i 'WIZLABM naglowek Fado (nowa baza)'

  # --- porownanie liczby wierszy wszystkich tabel
  $po = Get-Liczby $nowa
  $roz = @(); foreach ($k in $przed.Keys) { $ocz = $przed[$k] + $(if ($k -eq 'WIZLABM' -and $wynik.fado_naglowek -eq 0) { 1 } else { 0 }); if ($po[$k] -ne $ocz) { $roz += "$k $($przed[$k])->$($po[$k])" } }
  if ($po.Count -ne $przed.Count) { $roz += "tabel $($przed.Count)->$($po.Count)" }
  if ($roz) { throw "Roznice liczby wierszy: $($roz -join ', ')" }
  $wynik.kroki += "liczba wierszy zgodna w $($po.Count) tabelach (WIZLABM +1 naglowek Fado)"; Write-Dziennik $wynik.kroki[-1]
  $k2 = Invoke-FbSql $nowa $SqlStan; Assert-Ok $k2 'kontrola nowej'
  if ([int](Get-Val $k2 'M') -ne 1) { throw 'Naglowek Fado nie widoczny w nowej bazie' }
  if ([int](Get-Val $k2 'P') -gt 0) { throw 'Ktos podlaczyl sie do nowej bazy' }

  # --- zamiana plikow (te same uprawnienia)
  Get-Acl -LiteralPath $db | Set-Acl -LiteralPath $nowa
  Rename-Item -LiteralPath $db -NewName (Split-Path $stara -Leaf)
  $zamien = $true
  Rename-Item -LiteralPath $nowa -NewName (Split-Path $db -Leaf)
  $wynik.kroki += "zamiana: stara baza -> $stara, nowa -> $db"; Write-Dziennik $wynik.kroki[-1]; $Ansible.Changed = $true
} catch {
  $blad = "$_"
  if ($zamien -and -not (Test-Path -LiteralPath $db)) { Rename-Item -LiteralPath $stara -NewName (Split-Path $db -Leaf) }
  if (Test-Path -LiteralPath $db) { Invoke-Fb $gfix @('-online', 'normal', "localhost:$db") | Out-Null }
  if ((Test-Path -LiteralPath $nowa) -and (Test-Path -LiteralPath $db)) { Remove-Item -LiteralPath $nowa -Force -ErrorAction SilentlyContinue }
  Write-Dziennik "BLAD, przywrocono stara baze online: $blad"
  throw "PRZERWANO, stara baza przywrocona online: $blad | kroki: $($wynik.kroki -join ' ; ')"
}

# --- kontrola koncowa
$k = Invoke-FbSql $db $SqlStan; Assert-Ok $k 'kontrola koncowa'
$wynik.po = [ordered]@{ wersja = (Get-Val $k 'V'); parametry = (Get-Val $k 'S'); fado_naglowek = [int](Get-Val $k 'M'); fado_wyniki = [int](Get-Val $k 'B'); log_dup = (Get-Val $k 'L'); wizlabd_dup = (Get-Val $k 'D') }
if (($wynik.parametry -replace '^\S+ ', '') -ne ($wynik.po.parametry -replace '^\S+ ', '')) { $wynik.uwaga = 'parametry bazy inne niz w starej - sprawdzic' }
if ($wynik.po.parametry -notmatch '^0 ') { throw "Nowa baza nie jest online: $($wynik.po.parametry)" }
[pscustomobject]$wynik
