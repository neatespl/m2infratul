<#
  KlinikaXP - przygotowanie serwera stanu dla klinikaxp-update.ps1.
  M2RAPP01 (Radiowa) i M2SRVAPP20 (Woloska - tylko po 20:30).

  Uruchomic RAZ jako administrator domeny, z katalogu, w ktorym lezy tez klinikaxp-update.ps1:
    powershell -ExecutionPolicy Bypass -File .\klinikaxp-serwer-setup.ps1
  Opcje: -AppDir 'D:\...\KlinikaXP'     gdy KlinikaXP na serwerze nie jest w C:\BRI\KlinikaXP (bin\klinika.exe
                                        = wersja, do ktorej beda aktualizowane komputery tej lokalizacji)
         -Baza 'C:\BRI\...\WOLOSKA.FDB'  gdy automatyczny wybor (najwiekszy *.FDB) trafi zle (baza tylko informacyjnie)
         -FbHaslo '...'                 gdy SYSDBA ma inne haslo niz domyslne
  Ponowne uruchomienie jest bezpieczne (aktualizuje kopie skryptu i zadanie).

  Tworzy:
   - C:\KlinikaXP-aktualizacje, udzial ukryty \\SERWER\KlinikaXP$: stan.txt, podsumowanie.txt/.csv, logi\, klienci\
     NTFS: Administratorzy i SYSTEM pelne; Komputery domeny odczyt, w logi\ i klienci\ modyfikacja
   - C:\ProgramData\KlinikaXP-update: kopia skryptu + log serwera (tylko Administratorzy i SYSTEM)
   - zadanie \Marcel2\KlinikaXP - stan serwera: co godzine i przy starcie, konto SYSTEM
#>
#Requires -RunAsAdministrator
param(
  [string]$Folder  = 'C:\KlinikaXP-aktualizacje',
  [string]$AppDir  = 'C:\BRI\KlinikaXP',
  [string]$Baza    = '',
  [string]$FbHaslo = ''
)
$ErrorActionPreference = 'Stop'
$prog = 'C:\ProgramData\KlinikaXP-update'
$task = 'KlinikaXP - stan serwera'
$src = Join-Path $PSScriptRoot 'klinikaxp-update.ps1'
if (-not (Test-Path -LiteralPath $src)) { throw "brak $src - skopiuj oba skrypty do jednego katalogu" }

function Invoke-Icacls([string[]]$a) {
  $o = & icacls.exe @a 2>&1
  if ($LASTEXITCODE -ne 0) { throw "icacls $($a -join ' '): $o" }
}

# grupa "Komputery domeny" (SID domeny + 515) - konto, jakim lacza sie skrypty uruchamiane jako SYSTEM
$dom = [DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain()
$domSid = New-Object Security.Principal.SecurityIdentifier($dom.GetDirectoryEntry().Properties['objectSid'][0], 0)
$sidKomp = "$($domSid.Value)-515"
$nKomp = (New-Object Security.Principal.SecurityIdentifier($sidKomp)).Translate([Security.Principal.NTAccount]).Value
Write-Host "Domena $($dom.Name), komputery domeny: $nKomp ($sidKomp)"

# 1. katalogi i uprawnienia
New-Item -ItemType Directory -Force -Path $Folder, (Join-Path $Folder 'logi'), (Join-Path $Folder 'klienci'), $prog | Out-Null
Invoke-Icacls @($Folder, '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', "*$($sidKomp):(OI)(CI)RX")
foreach ($d in 'logi', 'klienci') { Invoke-Icacls @((Join-Path $Folder $d), '/grant:r', "*$($sidKomp):(OI)(CI)M") }
Invoke-Icacls @($prog, '/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F')
Write-Host "Katalogi: $Folder, $prog - uprawnienia ustawione"

# 2. udzial ukryty KlinikaXP$ (uprawnienia udzialu szerokie, ogranicza NTFS)
$nAdm  = (New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')).Translate([Security.Principal.NTAccount]).Value
$nAuth = (New-Object Security.Principal.SecurityIdentifier('S-1-5-11')).Translate([Security.Principal.NTAccount]).Value
$sh = Get-SmbShare -Name 'KlinikaXP$' -ErrorAction SilentlyContinue
if (-not $sh) {
  New-SmbShare -Name 'KlinikaXP$' -Path $Folder -FullAccess $nAdm -ChangeAccess $nAuth -Description 'KlinikaXP: stan serwera i raporty klientow (klinikaxp-update.ps1)' | Out-Null
  Write-Host "Udzial \\$env:COMPUTERNAME\KlinikaXP`$ utworzony"
} elseif ($sh.Path -ne $Folder) { throw "udzial KlinikaXP`$ juz istnieje i wskazuje na $($sh.Path)" }
else { Write-Host "Udzial \\$env:COMPUTERNAME\KlinikaXP`$ juz jest" }

# 3. skrypt (+ haslo Firebird, jesli inne niz domyslne)
Copy-Item -LiteralPath $src -Destination (Join-Path $prog 'klinikaxp-update.ps1') -Force
if ($FbHaslo) { Set-Content -LiteralPath (Join-Path $prog 'firebird.txt') -Value $FbHaslo -Encoding ASCII; Write-Host "Haslo SYSDBA zapisane w $prog\firebird.txt" }

# 4. zadanie harmonogramu: co godzine + przy starcie, SYSTEM
if (-not (Test-Path -LiteralPath (Join-Path $AppDir 'bin\klinika.exe'))) { Write-Warning "brak $AppDir\bin\klinika.exe - podaj -AppDir, inaczej komputery nie beda aktualizowane" }
$arg = "-NoProfile -ExecutionPolicy Bypass -File `"$prog\klinikaxp-update.ps1`" -Tryb Serwer -Folder `"$Folder`" -AppDir `"$AppDir`""
if ($Baza) { $arg += " -Baza `"$Baza`"" }
$tHour = New-ScheduledTaskTrigger -Daily -At '00:05'
$tHour.Repetition = (New-ScheduledTaskTrigger -Once -At '00:05' -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Days 1)).Repetition
$tBoot = New-ScheduledTaskTrigger -AtStartup
$tBoot.Delay = 'PT5M'
Register-ScheduledTask -TaskPath '\Marcel2\' -TaskName $task -Force `
  -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg) -Trigger $tHour, $tBoot `
  -Principal (New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest) `
  -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -StartWhenAvailable -MultipleInstances IgnoreNew) `
  -Description 'Wersja klinika.exe serwera (warunek aktualizacji klientow) i bazy -> stan.txt; podsumowanie klientow. Skrypt: m2infratul/windows/klinikaxp-update.ps1' | Out-Null
Write-Host "Zadanie \Marcel2\$task zarejestrowane"

# 5. pierwsze uruchomienie i wynik
$t0 = Get-Date
Start-ScheduledTask -TaskPath '\Marcel2\' -TaskName $task
do {
  Start-Sleep -Seconds 2
  $info = Get-ScheduledTaskInfo -TaskPath '\Marcel2\' -TaskName $task
  $state = (Get-ScheduledTask -TaskPath '\Marcel2\' -TaskName $task).State
} until (($info.LastRunTime -ge $t0.AddSeconds(-2) -and $state -ne 'Running') -or ((Get-Date) - $t0).TotalSeconds -gt 120)
Write-Host "`nWynik zadania: $($info.LastTaskResult) (0 = OK, 28 = blad odczytu - patrz blad= w stan.txt)"
Write-Host "--- $Folder\stan.txt:"
Get-Content -LiteralPath (Join-Path $Folder 'stan.txt') -ErrorAction SilentlyContinue
Write-Host "--- log serwera:"
Get-ChildItem -LiteralPath $prog -Filter 'serwer-*.log' | Sort-Object LastWriteTime | Select-Object -Last 1 | Get-Content -Tail 4
