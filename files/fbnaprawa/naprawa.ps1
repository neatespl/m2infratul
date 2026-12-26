param([string]$Bin, [string]$Dane, [string]$Baza, [string]$Haslo, [string]$Lok, [string]$Tryb)
# Jednorazowa naprawa danych produkcyjnych KlinikaXP (Firebird 2.5) - zatwierdzone 23.12.2026, wykonanie 26.12.2026.
# Cel: nocna kopia z testem odtworzenia bez bledow. Kazdy zmieniany/usuwany wiersz najpierw do pliku w katalogu Data.
#  - obie bazy: duplikaty LOG.REC_ID -> zostaje pierwszy wiersz
#  - R: WIZLABD.AUTONR 10643131 (2 wiersze) -> nowy numer dostaje wiersz Fado (WIZ_ID 10316044), NIE Tuli
#       + naglowek WIZLABM dla wizyty Fado (SCHEME2=10000003 Biochemia krwi, SCHEME3=19364 LW T4) - wyniki staja sie widoczne
#  - W: CUSTOMER z pustym CUST_ID (1 wiersz) -> usuniety
# Tryb: sprawdz (tylko odczyt) | napraw (kopia gbak przed zmianami + naprawy)
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
$isql = Join-Path $Bin 'isql.exe'; $gbak = Join-Path $Bin 'gbak.exe'
$db = Join-Path $Dane "$Baza.FDB"; $dbc = "localhost:$db"
$dzien = Get-Date -Format 'yyyyMMdd-HHmm'
$dziennik = Join-Path $Dane "$Baza-naprawa-20261226.txt"
function Write-Dziennik([string]$m) { "$(Get-Date -Format s) $m" | Out-File -LiteralPath $dziennik -Append -Encoding utf8 }
function Invoke-FbSql([string]$Sql) {
  $ErrorActionPreference = 'Continue'
  $f = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($f, "SET HEADING OFF;`n$Sql`n")
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $Haslo
  try { $o = & $isql -q -i $f $dbc 2>&1 | ForEach-Object { "$_" } }
  finally { Remove-Item $f -Force -ErrorAction SilentlyContinue; Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  @($o | Where-Object { $_ -match '\S' } | ForEach-Object { ($_ -replace '\s{2,}', ' ').Trim() })
}
function Assert-Ok($lines, [string]$co) { $b = @($lines | Where-Object { $_ -match 'Statement failed|SQLSTATE|Unable to complete|violation|error' }); if ($b) { throw "$co : $(($b | Select-Object -First 4) -join ' ')" } }
function Get-Val($lines, [string]$tag) { (($lines | Where-Object { $_ -like "$tag|*" } | Select-Object -First 1) -replace "^$([regex]::Escape($tag))\|", '') }
function Export-Rows([string]$Nazwa, [string]$Select) {
  $plik = Join-Path $Dane "$Baza-$Nazwa-$dzien.txt"
  $e = Invoke-FbSql "SET LIST ON;`nSET BLOB ALL;`nOUTPUT $plik;`n$Select;`nOUTPUT;"
  Assert-Ok $e "$Nazwa eksport"
  if (-not (Test-Path -LiteralPath $plik) -or (Get-Item -LiteralPath $plik).Length -lt 10) { throw "$Nazwa : pusty eksport - przerywam bez zmian" }
  $plik
}

# --- stan (tylko odczyt)
$s = Invoke-FbSql @"
SELECT 'P|'||COUNT(*) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;
SELECT 'H|'||LIST(DISTINCT COALESCE(MON`$REMOTE_ADDRESS,'?'),' ') FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;
SELECT 'L|'||COALESCE(SUM(C-1),0) FROM (SELECT COUNT(*) C FROM LOG GROUP BY REC_ID+0 HAVING COUNT(*)>1);
SELECT 'D|'||COUNT(*) FROM (SELECT AUTONR+0 A FROM WIZLABD GROUP BY 1 HAVING COUNT(*)>1);
SELECT 'A|'||COUNT(*) FROM WIZLABD WHERE AUTONR+0 = 10643131;
SELECT 'F|'||COUNT(*) FROM WIZLABD WHERE AUTONR+0 = 10643131 AND WIZ_ID = 10316044;
SELECT 'M|'||COUNT(*) FROM WIZLABM WHERE WIZ_ID = 10316044;
SELECT 'Z|'||COUNT(*) FROM WIZYTY WHERE WIZ_ID = 10316044;
SELECT 'C|'||COUNT(*) FROM CUSTOMER WHERE CUST_ID IS NULL;
"@
Assert-Ok $s 'stan'
$st = [ordered]@{ polaczenia = [int](Get-Val $s 'P'); skad = (Get-Val $s 'H'); log_nadmiar = [int64](Get-Val $s 'L'); wizlabd_duplikaty = [int](Get-Val $s 'D')
                  wizlabd_10643131 = [int](Get-Val $s 'A'); fado_wiersz = [int](Get-Val $s 'F'); fado_naglowek = [int](Get-Val $s 'M'); fado_wizyta = [int](Get-Val $s 'Z')
                  customer_pusty = [int](Get-Val $s 'C') }
$wynik = [ordered]@{ tryb = $Tryb; przed = $st; kopia = $null; zmiany = @(); pliki = @(); po = $null }
if ($Tryb -eq 'diag') {
  # klucz glowny/unikalne WIZLABM, generator z wyzwalacza, wartosc generatora vs MAX
  $k = Invoke-FbSql @"
SELECT 'K|'||TRIM(rc.RDB`$CONSTRAINT_NAME)||' '||TRIM(rc.RDB`$CONSTRAINT_TYPE)||' '||LIST(TRIM(s.RDB`$FIELD_NAME),',') FROM RDB`$RELATION_CONSTRAINTS rc JOIN RDB`$INDEX_SEGMENTS s ON s.RDB`$INDEX_NAME = rc.RDB`$INDEX_NAME WHERE rc.RDB`$RELATION_NAME = 'WIZLABM' AND rc.RDB`$CONSTRAINT_TYPE IN ('PRIMARY KEY','UNIQUE') GROUP BY rc.RDB`$CONSTRAINT_NAME, rc.RDB`$CONSTRAINT_TYPE;
SELECT 'T|'||TRIM(tr.RDB`$TRIGGER_NAME)||' typ '||tr.RDB`$TRIGGER_TYPE||' aktywny '||(1-COALESCE(tr.RDB`$TRIGGER_INACTIVE,0)) FROM RDB`$TRIGGERS tr WHERE tr.RDB`$RELATION_NAME = 'WIZLABM';
SELECT 'G|'||TRIM(d.RDB`$DEPENDED_ON_NAME) FROM RDB`$TRIGGERS tr JOIN RDB`$DEPENDENCIES d ON d.RDB`$DEPENDENT_NAME = tr.RDB`$TRIGGER_NAME AND d.RDB`$DEPENDED_ON_TYPE = 14 WHERE tr.RDB`$RELATION_NAME = 'WIZLABM';
"@
  Assert-Ok $k 'diag'
  $wynik.diag = @($k | Where-Object { $_ -match '^[KTG]\|' })
  foreach ($gn in @($k | Where-Object { $_ -like 'G|*' } | ForEach-Object { $_.Substring(2) })) {
    $v = Invoke-FbSql "SELECT 'V|'||GEN_ID(`"$gn`", 0) FROM RDB`$DATABASE;"; $wynik.diag += "generator $gn = $(Get-Val $v 'V')" }
  foreach ($kk in @($k | Where-Object { $_ -like 'K|*' })) {
    $cols = ($kk -split ' ')[-1]
    if ($cols -notmatch ',') { $m = Invoke-FbSql "SELECT 'X|'||MAX(`"$cols`"+0)||' n='||COUNT(*) FROM WIZLABM;"; $wynik.diag += "MAX($cols) = $(Get-Val $m 'X')" } }
  $wynik.diag += @(Invoke-FbSql "SELECT 'N|'||COUNT(*) FROM WIZLABM WHERE WIZ_ID+0 = 10316044;`nSELECT 'I|'||COUNT(*) FROM WIZLABM WHERE WIZ_ID = 10316044;`nSELECT 'S|'||COUNT(*) FROM WIZLABM WHERE WIZ_ID BETWEEN 10316040 AND 10316050;`nSET BLOB ALL;`nSELECT 'Z|'||RDB`$TRIGGER_SOURCE FROM RDB`$TRIGGERS WHERE RDB`$TRIGGER_NAME = 'WIZLABM_BIU0';")
  [pscustomobject]$wynik; return
}
if ($Tryb -ne 'napraw') { [pscustomobject]$wynik; return }

# --- KlinikaXP na serwerze (np. rozlaczona sesja RDP): od 20:30 zamykana, wczesniej stop
$proc = @(Get-Process | Where-Object { $_.Path -like 'C:\BRI\*' })
if ($proc) {
  if ((Get-Date -Format 'HH:mm') -lt '20:30') { throw "Na serwerze dziala KlinikaXP ($($proc.Count) proc.) - przed 20:30 nie zamykam" }
  $proc | Stop-Process -Force; Start-Sleep -Seconds 10
  $wynik.zmiany += "zamknieto KlinikaXP na serwerze ($($proc.Count) proc.)"; Write-Dziennik "zamknieto KlinikaXP na serwerze ($($proc.Count) proc.)"
  $s2 = Invoke-FbSql "SELECT 'P|'||COUNT(*) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;
SELECT 'H|'||LIST(DISTINCT COALESCE(MON`$REMOTE_ADDRESS,'?'),' ') FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;"
  Assert-Ok $s2 'polaczenia po zamknieciu'
  $st.polaczenia = [int](Get-Val $s2 'P'); $st.skad = Get-Val $s2 'H'
}
# --- warunki bezpieczenstwa (przed jakakolwiek zmiana)
if ($st.polaczenia -gt 0) { throw "Baza ma $($st.polaczenia) polaczen ($($st.skad)) - zamknij KlinikaXP na wszystkich komputerach" }
if (Get-Process klinika -ErrorAction SilentlyContinue) { throw 'Na serwerze dziala KlinikaXP (klinika.exe) - zamknij program' }
if ($Lok -eq 'R') {
  if ($st.wizlabd_duplikaty -gt 1 -or ($st.wizlabd_duplikaty -eq 1 -and -not ($st.wizlabd_10643131 -eq 2 -and $st.fado_wiersz -eq 1))) {
    throw "WIZLABD: inne duplikaty niz uzgodniony 10643131 (duplikatow $($st.wizlabd_duplikaty), 10643131: $($st.wizlabd_10643131), Fado: $($st.fado_wiersz)) - decyzja czlowieka" }
  if ($st.fado_naglowek -eq 0 -and $st.fado_wizyta -ne 1) { throw 'Brak wizyty Fado (WIZYTY 10316044) - nie odtwarzam naglowka' }
} elseif ($st.wizlabd_duplikaty -gt 0) { throw "WIZLABD: duplikaty AUTONR ($($st.wizlabd_duplikaty)) - nieuzgodnione, decyzja czlowieka" }
if ($Lok -eq 'W' -and $st.customer_pusty -gt 1) { throw "CUSTOMER: pustych CUST_ID $($st.customer_pusty) (uzgodniony 1) - decyzja czlowieka" }

# --- kopia gbak przed naprawa (zostaje w katalogu Data)
$fbk = Join-Path $Dane "$Baza-przed-naprawa-$dzien.fbk"; $glog = "$fbk.log"
$len = (Get-Item -LiteralPath $db).Length; $free = (Get-PSDrive ($Dane.Substring(0, 1))).Free
if ($free -lt ($len + 2GB)) { throw ('Za malo miejsca na kopie: wolne {0:N1} GB, potrzeba {1:N1} GB' -f ($free / 1GB), (($len + 2GB) / 1GB)) }
$ErrorActionPreference = 'Continue'
$env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $Haslo
$t = [Diagnostics.Stopwatch]::StartNew()
& $gbak -b -g -v -se localhost:service_mgr $db $fbk -y $glog 2>&1 | Out-Null; $rc = $LASTEXITCODE
Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue
$ErrorActionPreference = 'Stop'
if ($rc -ne 0 -or -not (Select-String -LiteralPath $glog -Pattern 'closing file, committing, and finishing' -Quiet)) {
  throw "Kopia gbak przed naprawa nieudana (kod $rc) - nic nie zmieniono: $((Get-Content -LiteralPath $glog -Tail 3 -ErrorAction SilentlyContinue) -join ' | ')" }
$wynik.kopia = "$fbk ($([math]::Round((Get-Item -LiteralPath $fbk).Length / 1MB)) MB, $([int]$t.Elapsed.TotalSeconds) s)"
Write-Dziennik "kopia przed naprawa: $($wynik.kopia)"

# --- LOG: duplikaty REC_ID
if ($st.log_nadmiar -gt 0) {
  $dup = 'SELECT REC_ID+0 R FROM LOG GROUP BY 1 HAVING COUNT(*)>1'
  $plik = Export-Rows 'LOG-duplikaty' "SELECT l.RDB`$DB_KEY AS DBKEY, l.* FROM LOG l JOIN ($dup) d ON l.REC_ID = d.R ORDER BY l.REC_ID, l.RDB`$DB_KEY"
  $d = Invoke-FbSql @"
SET TERM ^ ;
EXECUTE BLOCK RETURNS (USUNIETO INTEGER) AS
DECLARE R BIGINT; DECLARE K CHAR(8) CHARACTER SET OCTETS; DECLARE I INTEGER;
BEGIN
  USUNIETO = 0;
  FOR $dup INTO :R DO BEGIN
    I = 0;
    FOR SELECT RDB`$DB_KEY FROM LOG WHERE REC_ID = :R ORDER BY RDB`$DB_KEY INTO :K DO BEGIN
      I = I + 1;
      IF (I > 1) THEN BEGIN DELETE FROM LOG WHERE RDB`$DB_KEY = :K; USUNIETO = USUNIETO + 1; END
    END
  END
  SUSPEND;
END^
SET TERM ; ^
COMMIT;
"@
  Assert-Ok $d 'LOG usuwanie'
  $n = [int](($d | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1))
  $wynik.zmiany += "LOG: usunieto $n zdublowanych wierszy"; $wynik.pliki += $plik; $Ansible.Changed = $true
  Write-Dziennik "LOG: usunieto $n duplikatow REC_ID (kopia: $plik)"
}

if ($Lok -eq 'R') {
  # --- WIZLABD 10643131: nowy numer dla wiersza Fado (generator z wyzwalacza tabeli, jesli jest - inaczej MAX+1)
  if ($st.wizlabd_10643131 -eq 2 -and $st.fado_wiersz -eq 1) {
    $plik = Export-Rows 'WIZLABD-10643131' 'SELECT t.RDB$DB_KEY AS DBKEY, t.* FROM WIZLABD t WHERE t.AUTONR+0 = 10643131 ORDER BY t.WIZ_ID'
    $g = Invoke-FbSql "SELECT 'G|'||TRIM(d.RDB`$DEPENDED_ON_NAME) FROM RDB`$TRIGGERS tr JOIN RDB`$DEPENDENCIES d ON d.RDB`$DEPENDENT_NAME = tr.RDB`$TRIGGER_NAME AND d.RDB`$DEPENDED_ON_TYPE = 14 WHERE tr.RDB`$RELATION_NAME = 'WIZLABD';"
    Assert-Ok $g 'WIZLABD generator'
    $gen = Get-Val $g 'G'
    $nowy = if ($gen) { "GEN_ID(`"$gen`", 1)" } else { '(SELECT MAX(AUTONR+0)+1 FROM WIZLABD)' }
    $u = Invoke-FbSql @"
SET TERM ^ ;
EXECUTE BLOCK RETURNS (NOWY BIGINT) AS
DECLARE M BIGINT;
BEGIN
  SELECT MAX(AUTONR+0) FROM WIZLABD INTO :M;
  NOWY = $nowy;
  IF (NOWY > M) THEN
    UPDATE WIZLABD SET AUTONR = :NOWY WHERE AUTONR+0 = 10643131 AND WIZ_ID = 10316044;
  ELSE NOWY = -1;
  SUSPEND;
END^
SET TERM ; ^
COMMIT;
"@
    Assert-Ok $u 'WIZLABD przenumerowanie'
    $nr = ($u | Where-Object { $_ -match '^-?\d+$' } | Select-Object -First 1)
    if (-not $nr -or [int64]$nr -le 0) { throw "WIZLABD: nowy numer nie wiekszy niz MAX (generator $gen) - bez zmian" }
    $wynik.zmiany += "WIZLABD: wiersz Fado (WIZ_ID 10316044) AUTONR 10643131 -> $nr (generator: $(if ($gen) { $gen } else { 'brak, MAX+1' }))"
    $wynik.pliki += $plik; $Ansible.Changed = $true
    Write-Dziennik "WIZLABD: wiersz Fado WIZ_ID 10316044 AUTONR 10643131 -> $nr; wiersz Tuli bez zmian (kopia: $plik)"
  }
  # --- naglowek WIZLABM dla wizyty Fado
  if ($st.fado_naglowek -eq 0) {
    $i = Invoke-FbSql @"
INSERT INTO WIZLABM (WIZ_ID, CUST_ID, ANI_ID, DATA, GODZ, DOCTOR_ID, SCHEME1, SCHEME2, SCHEME3, CUST_INFORMED, SCH_NOTE2, SCH_NOTE3)
SELECT w.WIZ_ID, w.CUST_ID, w.ANI_ID, w.DATA, w."HOUR", w.DOCTOR_ID, 0, 10000003, 19364, 'F',
 (SELECT NAZWA_BAD FROM LABSCHM WHERE SCHEME_ID=10000003), (SELECT NAZWA_BAD FROM LABSCHM WHERE SCHEME_ID=19364)
FROM WIZYTY w WHERE w.WIZ_ID=10316044 AND NOT EXISTS (SELECT 1 FROM WIZLABM m WHERE m.WIZ_ID=10316044);
COMMIT;
"@
    Assert-Ok $i 'WIZLABM naglowek Fado'
    $plik = Export-Rows 'WIZLABM-Fado-dodany' 'SELECT m.* FROM WIZLABM m WHERE m.WIZ_ID = 10316044'
    $wynik.zmiany += 'WIZLABM: dodany naglowek badan wizyty Fado (WIZ_ID 10316044): Biochemia krwi + LW T4'
    $wynik.pliki += $plik; $Ansible.Changed = $true
    Write-Dziennik "WIZLABM: dodany naglowek wizyty Fado WIZ_ID 10316044 (zapis: $plik)"
  }
}

if ($Lok -eq 'W' -and $st.customer_pusty -eq 1) {
  $plik = Export-Rows 'CUSTOMER-pusty-klucz' 'SELECT c.RDB$DB_KEY AS DBKEY, c.* FROM CUSTOMER c WHERE c.CUST_ID IS NULL'
  $d = Invoke-FbSql "DELETE FROM CUSTOMER WHERE CUST_ID IS NULL;`nCOMMIT;"
  Assert-Ok $d 'CUSTOMER usuwanie'
  $wynik.zmiany += 'CUSTOMER: usuniety 1 wiersz z pustym CUST_ID'; $wynik.pliki += $plik; $Ansible.Changed = $true
  Write-Dziennik "CUSTOMER: usuniety wiersz z pustym CUST_ID (kopia: $plik)"
}

# --- kontrola po naprawie
$p = Invoke-FbSql @"
SELECT 'L|'||COALESCE(SUM(C-1),0) FROM (SELECT COUNT(*) C FROM LOG GROUP BY REC_ID+0 HAVING COUNT(*)>1);
SELECT 'D|'||COUNT(*) FROM (SELECT AUTONR+0 A FROM WIZLABD GROUP BY 1 HAVING COUNT(*)>1);
SELECT 'M|'||COUNT(*) FROM WIZLABM WHERE WIZ_ID = 10316044;
SELECT 'C|'||COUNT(*) FROM CUSTOMER WHERE CUST_ID IS NULL;
"@
Assert-Ok $p 'kontrola po naprawie'
$wynik.po = [ordered]@{ log_nadmiar = [int64](Get-Val $p 'L'); wizlabd_duplikaty = [int](Get-Val $p 'D'); fado_naglowek = [int](Get-Val $p 'M'); customer_pusty = [int](Get-Val $p 'C') }
if ($wynik.po.log_nadmiar -or $wynik.po.wizlabd_duplikaty -or $wynik.po.customer_pusty) { throw "Po naprawie nadal sa wady: $($wynik.po | ConvertTo-Json -Compress)" }
[pscustomobject]$wynik
