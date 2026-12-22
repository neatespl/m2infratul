param([string]$Isql, [string]$Db, [string]$Haslo, [string]$LogTab, [string]$LogKol, [string[]]$Naprawialne)
# Kontrola bazy Firebird 2.5 przed migracja (TYLKO ODCZYT):
#  - duplikaty kluczy PRIMARY KEY / UNIQUE (odczyt bez indeksu: kolumna+0 / kolumna||'' - indeks moze "ukrywac" duplikat)
#  - NULL w kolumnach NOT NULL (gbak 3.0 nie odtworzy takiej bazy)
#  - duplikaty LOG.REC_ID (tabela bez PK)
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
function Test-Blad($lines) { @($lines | Where-Object { $_ -match 'Statement failed|SQLSTATE|Unable to complete|password' }) }

$t = [Diagnostics.Stopwatch]::StartNew()
$pol = Invoke-FbSql "SELECT 'POL|'||COUNT(*) FROM MON`$ATTACHMENTS WHERE MON`$ATTACHMENT_ID<>CURRENT_CONNECTION AND MON`$REMOTE_PROCESS IS NOT NULL;"
$b = Test-Blad $pol; if ($b) { throw "Nie moge polaczyc sie z baza 2.5: $($b -join ' ')" }
$polaczenia = [int](($pol | Where-Object { $_ -like 'POL|*' } | Select-Object -First 1) -replace '^POL\|', '')

# klucze PK/UNIQUE
$meta = Invoke-FbSql @"
SELECT 'K|'||TRIM(rc.RDB`$RELATION_NAME)||'|'||TRIM(rc.RDB`$CONSTRAINT_NAME)||'|'||TRIM(rc.RDB`$CONSTRAINT_TYPE)||'|'||TRIM(s.RDB`$FIELD_NAME)||'|'||f.RDB`$FIELD_TYPE
FROM RDB`$RELATION_CONSTRAINTS rc
JOIN RDB`$INDEX_SEGMENTS s ON s.RDB`$INDEX_NAME = rc.RDB`$INDEX_NAME
JOIN RDB`$RELATION_FIELDS rf ON rf.RDB`$RELATION_NAME = rc.RDB`$RELATION_NAME AND rf.RDB`$FIELD_NAME = s.RDB`$FIELD_NAME
JOIN RDB`$FIELDS f ON f.RDB`$FIELD_NAME = rf.RDB`$FIELD_SOURCE
WHERE rc.RDB`$CONSTRAINT_TYPE IN ('PRIMARY KEY','UNIQUE') AND rc.RDB`$RELATION_NAME NOT STARTING 'RDB`$' AND rc.RDB`$RELATION_NAME NOT STARTING 'MON`$'
ORDER BY rc.RDB`$RELATION_NAME, rc.RDB`$CONSTRAINT_NAME, s.RDB`$FIELD_POSITION;
SELECT 'N|'||TRIM(rf.RDB`$RELATION_NAME)||'|'||TRIM(rf.RDB`$FIELD_NAME)
FROM RDB`$RELATION_FIELDS rf
JOIN RDB`$RELATIONS r ON r.RDB`$RELATION_NAME = rf.RDB`$RELATION_NAME
JOIN RDB`$FIELDS f ON f.RDB`$FIELD_NAME = rf.RDB`$FIELD_SOURCE
WHERE COALESCE(r.RDB`$SYSTEM_FLAG,0) = 0 AND r.RDB`$VIEW_BLR IS NULL AND COALESCE(r.RDB`$RELATION_TYPE,0) = 0
  AND f.RDB`$COMPUTED_BLR IS NULL AND (rf.RDB`$NULL_FLAG = 1 OR f.RDB`$NULL_FLAG = 1)
ORDER BY 1;
"@
$b = Test-Blad $meta; if ($b) { throw "Blad odczytu metadanych: $($b -join ' ')" }

$klucze = [ordered]@{}
foreach ($l in ($meta | Where-Object { $_ -like 'K|*' })) {
  $p = $l.Split('|'); $id = "$($p[1])|$($p[2])"
  if (-not $klucze.Contains($id)) { $klucze[$id] = [pscustomobject]@{ tabela = $p[1]; nazwa = $p[2]; typ = $p[3]; kol = New-Object System.Collections.ArrayList } }
  [void]$klucze[$id].kol.Add([pscustomobject]@{ n = $p[4]; t = [int]$p[5] })
}
$nn = [ordered]@{}
foreach ($l in ($meta | Where-Object { $_ -like 'N|*' })) {
  $p = $l.Split('|'); if (-not $nn.Contains($p[1])) { $nn[$p[1]] = New-Object System.Collections.ArrayList }; [void]$nn[$p[1]].Add($p[2])
}
function Get-Wyr($k) {
  if ($k.t -in 7, 8, 10, 11, 12, 13, 16, 27, 35) { "`"$($k.n)`"+0" } elseif ($k.t -in 14, 37, 40) { "`"$($k.n)`"||''" } else { "`"$($k.n)`"" }
}
$sql = New-Object Text.StringBuilder
foreach ($k in $klucze.Values) {
  $w = ($k.kol | ForEach-Object { Get-Wyr $_ }) -join ', '
  $gdzie = if ($k.typ -eq 'UNIQUE') { ' WHERE ' + (($k.kol | ForEach-Object { "`"$($_.n)`" IS NOT NULL" }) -join ' AND ') } else { '' }
  [void]$sql.AppendLine("SELECT 'D|$($k.tabela)|$($k.nazwa)|$(($k.kol | ForEach-Object { $_.n }) -join ',')|'||COUNT(*)||'|'||COALESCE(SUM(C-1),0) FROM (SELECT COUNT(*) C FROM `"$($k.tabela)`"$gdzie GROUP BY $w HAVING COUNT(*)>1);")
}
foreach ($tab in $nn.Keys) {
  $w = ($nn[$tab] | ForEach-Object { "`"$_`" IS NULL" }) -join ' OR '
  [void]$sql.AppendLine("SELECT 'Z|$tab|'||COUNT(*) FROM `"$tab`" WHERE $w;")
}
[void]$sql.AppendLine("SELECT 'L|'||COUNT(*)||'|'||COALESCE(SUM(C-1),0) FROM (SELECT COUNT(*) C FROM `"$LogTab`" GROUP BY `"$LogKol`"+0 HAVING COUNT(*)>1);")
$wyn = Invoke-FbSql $sql.ToString()
$b = Test-Blad $wyn; if ($b) { throw "Blad kontroli: $(($b | Select-Object -First 4) -join ' ')" }

$dup = @(foreach ($l in ($wyn | Where-Object { $_ -like 'D|*' })) {
  $p = $l.Split('|'); if ([int64]$p[4] -gt 0) {
    [pscustomobject]@{ tabela = $p[1]; klucz = $p[2]; kolumny = $p[3]; wartosci = [int64]$p[4]; nadmiar = [int64]$p[5]; naprawialny = ($p[1] -in $Naprawialne) } } })
$nulle = @(foreach ($l in ($wyn | Where-Object { $_ -like 'Z|*' })) {
  $p = $l.Split('|'); if ([int64]$p[2] -gt 0) {
    $tab = $p[1]
    $kol = @(foreach ($c in $nn[$tab]) { $r = Invoke-FbSql "SELECT 'C|'||COUNT(*) FROM `"$tab`" WHERE `"$c`" IS NULL;"; $n = [int64](($r | Where-Object { $_ -like 'C|*' }) -replace '^C\|', ''); if ($n -gt 0) { "$c=$n" } })
    [pscustomobject]@{ tabela = $tab; wierszy = [int64]$p[2]; kolumny = $kol -join ', ' } } })
$lp = (($wyn | Where-Object { $_ -like 'L|*' } | Select-Object -First 1) -split '\|')
$blokujace = @($dup | Where-Object { -not $_.naprawialny } | ForEach-Object { "duplikat klucza $($_.klucz) w $($_.tabela) ($($_.kolumny)): $($_.wartosci) wartosci" }) +
             @($nulle | ForEach-Object { "NULL w kolumnach NOT NULL tabeli $($_.tabela): $($_.kolumny)" })
[pscustomobject]@{
  polaczenia     = $polaczenia
  kluczy         = $klucze.Count
  tabel_notnull  = $nn.Count
  duplikaty      = $dup
  nulle          = $nulle
  log_wartosci   = [int64]$lp[1]
  log_nadmiar    = [int64]$lp[2]
  do_naprawy     = (@($dup | Where-Object { $_.naprawialny }).Count -gt 0) -or ([int64]$lp[2] -gt 0)
  blokujace      = $blokujace
  sekund         = [int]$t.Elapsed.TotalSeconds
}
