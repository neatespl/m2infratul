param([string]$Isql, [string]$Db, [string]$Haslo, [string]$Dane, [string]$Baza, [string]$LogTab, [string]$LogKol, [string]$RegulyJson)
# Naprawy w bazie 2.5 przed migracja. Kazdy zmieniany/usuwany wiersz najpierw do pliku w katalogu Data.
#  - LOG: duplikaty REC_ID -> zostaje pierwszy wiersz (wg RDB$DB_KEY), reszta usunieta
#  - zdublowany klucz glowny z listy regul: najstarszy (sortuj) zostaje, pozostale -> MAX+1, MAX+2...
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
function Invoke-FbSql([string]$Sql) {
  $ErrorActionPreference = 'Continue'
  $f = [IO.Path]::GetTempFileName()
  [IO.File]::WriteAllText($f, "SET HEADING OFF;`n$Sql`n")
  $env:ISC_USER = 'SYSDBA'; $env:ISC_PASSWORD = $Haslo
  try { $o = & $Isql -q -i $f $Db 2>&1 | ForEach-Object { "$_" } }
  finally { Remove-Item $f -Force -ErrorAction SilentlyContinue; Remove-Item Env:ISC_PASSWORD -ErrorAction SilentlyContinue }
  @($o | Where-Object { $_ -match '\S' } | ForEach-Object { ($_ -replace '\s{2,}', ' ').Trim() })
}
function Assert-Ok($lines, [string]$co) { $b = @($lines | Where-Object { $_ -match 'Statement failed|SQLSTATE|Unable to complete' }); if ($b) { throw "$co : $(($b | Select-Object -First 4) -join ' ')" } }
function Get-Val($lines, [string]$tag) { (($lines | Where-Object { $_ -like "$tag|*" } | Select-Object -First 1) -replace "^$([regex]::Escape($tag))\|", '') }

$dzien = Get-Date -Format 'yyyyMMdd-HHmm'
$dziennik = Join-Path $Dane "$Baza-migracja-fb3.txt"
function Write-Dziennik([string]$m) { "$(Get-Date -Format s) $m" | Out-File -LiteralPath $dziennik -Append -Encoding utf8 }

$pol = Invoke-FbSql "SELECT 'P|'||COUNT(*) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;"
Assert-Ok $pol 'polaczenia'
if ([int](Get-Val $pol 'P') -gt 0) { throw "Baza ma $(Get-Val $pol 'P') polaczen - zamknij KlinikaXP na wszystkich komputerach" }

$wynik = [ordered]@{ log_usunieto = 0; przenumerowano = @(); pliki = @() }

# --- LOG
$dupLog = "SELECT `"$LogKol`"+0 R FROM `"$LogTab`" GROUP BY 1 HAVING COUNT(*)>1"
$n = Invoke-FbSql "SELECT 'N|'||COALESCE(SUM(C-1),0) FROM (SELECT COUNT(*) C FROM `"$LogTab`" GROUP BY `"$LogKol`"+0 HAVING COUNT(*)>1);"
Assert-Ok $n "$LogTab liczenie"
if ([int64](Get-Val $n 'N') -gt 0) {
  $plik = Join-Path $Dane "$Baza-$LogTab-duplikaty-$dzien.txt"
  $e = Invoke-FbSql "SET LIST ON;`nSET BLOB ALL;`nOUTPUT $plik;`nSELECT l.RDB`$DB_KEY AS DBKEY, l.* FROM `"$LogTab`" l JOIN ($dupLog) d ON l.`"$LogKol`" = d.R ORDER BY l.`"$LogKol`", l.RDB`$DB_KEY;`nOUTPUT;"
  Assert-Ok $e "$LogTab eksport"
  if (-not (Test-Path -LiteralPath $plik) -or (Get-Item -LiteralPath $plik).Length -lt 10) { throw "$LogTab : pusty eksport - przerywam bez usuwania" }
  $d = Invoke-FbSql @"
SET TERM ^ ;
EXECUTE BLOCK RETURNS (USUNIETO INTEGER) AS
DECLARE R BIGINT; DECLARE K CHAR(8) CHARACTER SET OCTETS; DECLARE I INTEGER;
BEGIN
  USUNIETO = 0;
  FOR $dupLog INTO :R DO BEGIN
    I = 0;
    FOR SELECT RDB`$DB_KEY FROM "$LogTab" WHERE "$LogKol" = :R ORDER BY RDB`$DB_KEY INTO :K DO BEGIN
      I = I + 1;
      IF (I > 1) THEN BEGIN DELETE FROM "$LogTab" WHERE RDB`$DB_KEY = :K; USUNIETO = USUNIETO + 1; END
    END
  END
  SUSPEND;
END^
SET TERM ; ^
COMMIT;
"@
  Assert-Ok $d "$LogTab usuwanie"
  $wynik.log_usunieto = [int](($d | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1))
  $wynik.pliki += $plik; $Ansible.Changed = $true
  Write-Dziennik "$LogTab : usunieto $($wynik.log_usunieto) duplikatow $LogKol (kopia: $plik)"
}

# --- zdublowane klucze glowne (reguly)
foreach ($r in (ConvertFrom-Json $RegulyJson)) {
  $T = $r.tabela; $K = $r.kolumna; $S = $r.sortuj
  $n = Invoke-FbSql "SELECT 'N|'||COUNT(*) FROM (SELECT `"$K`"+0 A FROM `"$T`" GROUP BY 1 HAVING COUNT(*)>1);"
  Assert-Ok $n "$T liczenie"
  if ([int64](Get-Val $n 'N') -eq 0) { continue }
  $fk = Invoke-FbSql "SELECT 'F|'||COUNT(*) FROM RDB`$REF_CONSTRAINTS ref JOIN RDB`$RELATION_CONSTRAINTS pk ON pk.RDB`$CONSTRAINT_NAME = ref.RDB`$CONST_NAME_UQ WHERE pk.RDB`$RELATION_NAME = '$T';"
  Assert-Ok $fk "$T klucze obce"
  if ([int](Get-Val $fk 'F') -gt 0) { throw "$T : na tabele wskazuja klucze obce - przenumerowanie wymaga decyzji czlowieka" }
  $dupSql = "SELECT `"$K`"+0 A FROM `"$T`" GROUP BY 1 HAVING COUNT(*)>1"
  # najpierw same wartosci (jeden przebieg tabeli) - IN (podzapytanie) Firebird liczy dla kazdego wiersza osobno = godziny
  $v = Invoke-FbSql "SELECT 'V|'||A FROM ($dupSql);"
  Assert-Ok $v "$T wartosci duplikatow"
  $wart = @($v | Where-Object { $_ -match '^V\|-?\d+$' } | ForEach-Object { $_.Substring(2) })
  if (-not $wart.Count) { throw "$T : nie odczytano wartosci duplikatow" }
  $plik = Join-Path $Dane "$Baza-$T-duplikaty-$dzien.txt"
  $e = Invoke-FbSql "SET LIST ON;`nSET BLOB ALL;`nOUTPUT $plik;`nSELECT t.RDB`$DB_KEY AS DBKEY, t.* FROM `"$T`" t WHERE t.`"$K`"+0 IN ($($wart -join ',')) ORDER BY t.`"$K`"+0, t.`"$S`";`nOUTPUT;"
  Assert-Ok $e "$T eksport"
  if (-not (Test-Path -LiteralPath $plik) -or (Get-Item -LiteralPath $plik).Length -lt 10) { throw "$T : pusty eksport - przerywam bez zmian" }
  $u = Invoke-FbSql @"
SET TERM ^ ;
EXECUTE BLOCK RETURNS (STARY BIGINT, NOWY BIGINT) AS
DECLARE A BIGINT; DECLARE M BIGINT; DECLARE KEY CHAR(8) CHARACTER SET OCTETS; DECLARE I INTEGER;
BEGIN
  SELECT MAX("$K"+0) FROM "$T" INTO :M;
  FOR $dupSql INTO :A DO BEGIN
    I = 0;
    FOR SELECT RDB`$DB_KEY FROM "$T" WHERE "$K"+0 = :A ORDER BY "$S" ASC NULLS FIRST, RDB`$DB_KEY INTO :KEY DO BEGIN
      I = I + 1;
      IF (I > 1) THEN BEGIN
        M = M + 1;
        UPDATE "$T" SET "$K" = :M WHERE RDB`$DB_KEY = :KEY;
        STARY = A; NOWY = M; SUSPEND;
      END
    END
  END
END^
SET TERM ; ^
COMMIT;
"@
  Assert-Ok $u "$T przenumerowanie"
  $zm = @($u | Where-Object { $_ -match '^\d+ \d+$' } | ForEach-Object { $p = $_ -split ' '; "$T.$K $($p[0]) -> $($p[1])" })
  $wynik.przenumerowano += $zm; $wynik.pliki += $plik; $Ansible.Changed = $true
  Write-Dziennik "$T : przenumerowano $($zm -join '; ') (nowszy wiersz wg $S; kopia: $plik)"
  $po = Invoke-FbSql "SELECT 'N|'||COUNT(*) FROM (SELECT `"$K`"+0 A FROM `"$T`" GROUP BY 1 HAVING COUNT(*)>1);"
  if ([int64](Get-Val $po 'N') -ne 0) { throw "$T : po naprawie nadal sa duplikaty" }
}

# --- nieaktywne indeksy (np. baza odtworzona z kopii przez gbak -i: PK z duplikatem zostal wylaczony)
# po naprawach wlaczamy je z powrotem - gbak przenosi stan "nieaktywny" do bazy FB3, a sprawdzenie wymaga 0
$wynik.wlaczone_indeksy = @()
$ni = Invoke-FbSql "SELECT 'I|'||TRIM(RDB`$INDEX_NAME) FROM RDB`$INDICES WHERE RDB`$INDEX_INACTIVE = 1 AND COALESCE(RDB`$SYSTEM_FLAG,0) = 0;"
Assert-Ok $ni 'nieaktywne indeksy'
$lista = @($ni | Where-Object { $_ -like 'I|*' } | ForEach-Object { $_.Substring(2) })
if ($lista.Count) {
  $a = Invoke-FbSql ("SET AUTODDL ON;`n" + (($lista | ForEach-Object { "ALTER INDEX `"$_`" ACTIVE;" }) -join "`n") + "`nCOMMIT;")
  Assert-Ok $a 'wlaczanie indeksow'
  $wynik.wlaczone_indeksy = $lista; $Ansible.Changed = $true
  Write-Dziennik "wlaczono nieaktywne indeksy: $($lista -join ', ')"
}
[pscustomobject]$wynik
