param([string]$GpoGuid, [string]$Domena)
# Czy GPO "KlinikaXP - Logowanie do bazy Firebird" weszlo: wpisy [EXTRA] ServerUserN/ServerPassN z GPO (SYSVOL)
# porownane z data.ini w profilach uzytkownikow. Wartosci (zakodowane haslo) NIE sa zwracane - tylko zgodnosc.
# Uruchamiac z become (dostep do SYSVOL z sesji WinRM). GPO uzytkownika wchodzi przy logowaniu.
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
$xmlP = "\\$Domena\SYSVOL\$Domena\Policies\$GpoGuid\User\Preferences\IniFiles\IniFiles.xml"
[xml]$x = Get-Content -LiteralPath $xmlP -Raw
$komp = $env:COMPUTERNAME
# wpisy dla tego komputera: bez filtra albo z filtrem nazwy komputera, w ktorym jest ta nazwa
$ocz = @{}
foreach ($i in $x.IniFiles.Ini) {
  $f = @($i.Filters.FilterComputer | Where-Object { $_ })
  if ($f.Count -and -not ($f | Where-Object { $_.name -eq $komp -and $_.not -ne '1' })) { continue }
  if ($i.Properties.section -eq 'EXTRA') { $ocz[$i.Properties.property] = $i.Properties.value }
}
function Read-Extra([string]$p) {
  $s = ''; $r = @{}
  foreach ($l in [IO.File]::ReadAllLines($p)) {
    if ($l -match '^\s*\[(.+)\]\s*$') { $s = $Matches[1]; continue }
    if ($s -eq 'EXTRA' -and $l -match '^\s*([^=]+?)\s*=(.*)$') { $r[$Matches[1]] = $Matches[2] }
  }
  $r
}
$prof = @()
foreach ($u in Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue) {
  $p = Join-Path $u.FullName 'AppData\Local\BRI\ClinicXP\Std\data.ini'
  if (-not (Test-Path -LiteralPath $p)) { continue }
  $e = Read-Extra $p
  $zle = @($ocz.Keys | Where-Object { $e[$_] -ne $ocz[$_] })
  $prof += [pscustomobject]@{ profil = $u.Name; ok = ($zle.Count -eq 0); brak = $zle; zmieniony = (Get-Item -LiteralPath $p).LastWriteTime.ToString('yyyy-MM-dd HH:mm') }
}
$stan = if (-not $ocz.Count) { 'BRAK WPISOW W GPO' }
        elseif (-not $prof.Count) { 'CZEKA NA LOGOWANIE' }
        elseif (@($prof | Where-Object ok).Count -eq $prof.Count) { 'OK' }
        elseif (@($prof | Where-Object ok).Count) { 'CZESCIOWO' }
        else { 'CZEKA NA LOGOWANIE' }
$Ansible.Result = @{ stan = $stan; wpisow_gpo = $ocz.Count; profile = $prof }
