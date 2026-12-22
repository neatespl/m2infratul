param([string]$Instalator, [string]$Sha256, [string]$Wersja, [string]$Baza, [string]$Haslo, [string]$KxpDir, [bool]$Okno)
# Stanowisko: klient Firebird 2.5 -> klient Firebird 3.x (tylko ClientComponent - bez serwera i bez narzedzi isql/gbak/gsec).
# Instalator x64 kladzie fbclient 64-bit do System32 i 32-bit do SysWOW64 (gds32.dll + fbclient.dll) - KlinikaXP jest 32-bit.
# Na koniec test polaczenia z baza przez 32-bit gds32.dll (jak KlinikaXP), silnym haslem (Srp - klient 2.5 by nie umial).
# Zwraca stan zamiast rzucac wyjatek - raport zbiera playbook.
$ErrorActionPreference = 'Stop'
$Ansible.Changed = $false
$k32 = 'C:\Windows\SysWOW64\gds32.dll'
function Get-V($p) { if (Test-Path -LiteralPath $p) { (Get-Item -LiteralPath $p).VersionInfo.FileVersion } else { 'BRAK' } }
$w = [ordered]@{ stan = ''; opis = ''; kroki = @(); przed = (Get-V $k32); po = ''; klinika = ''; narzedzia = @(); dll_w_kxp = @(); polaczenie = '' }
$kroki = New-Object System.Collections.ArrayList

try {
  # 1. Firebird 2.5 (klient i ewentualnie narzedzia/serwer) - z rejestru i z katalogow
  $fb25 = @(foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
    Get-ItemProperty $k -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match 'Firebird' -and $_.DisplayVersion -match '^2\.' } })
  # tylko katalogi z deinstalatorem (po deinstalacji zostaje pusty katalog/logi - to nie powod do ponownej instalacji)
  $kat25 = @(@('C:\Program Files (x86)\Firebird\Firebird_2_5', 'C:\Program Files\Firebird\Firebird_2_5') |
    Where-Object { Get-ChildItem -LiteralPath $_ -Filter 'unins*.exe' -ErrorAction SilentlyContinue })
  $trzeba = ((Get-V $k32) -notlike "*$Wersja*") -or $fb25.Count -or $kat25.Count

  if ($trzeba) {
    $kx = @(Get-Process klinika -ErrorAction SilentlyContinue)
    if ($kx.Count) {
      if (-not $Okno) { $w.stan = 'POMINIETY'; $w.opis = 'dziala KlinikaXP (przed 20:30 nie zamykam)'; $w.klinika = 'uruchomiona'; return }
      $kx | Stop-Process -Force; Start-Sleep 3; [void]$kroki.Add("zamknieto KlinikaXP ($($kx.Count) proc.)"); $w.klinika = 'zamknieta'
    }
    if ((Get-FileHash -LiteralPath $Instalator -Algorithm SHA256).Hash -ne $Sha256.ToUpper()) { throw 'zla suma SHA-256 instalatora' }
    foreach ($e in $fb25) {
      $u = if ($e.QuietUninstallString) { $e.QuietUninstallString } else { $e.UninstallString }
      if ($u -match '^"?([^"]+unins\d*\.exe)"?') {
        $p = Start-Process $Matches[1] -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -Wait -PassThru
        [void]$kroki.Add("deinstalacja $($e.DisplayName): kod $($p.ExitCode)") }
    }
    foreach ($d in $kat25) {   # pozostalosci bez wpisu w rejestrze
      $u = Get-ChildItem -LiteralPath $d -Filter 'unins*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($u) { $p = Start-Process $u.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -Wait -PassThru; [void]$kroki.Add("deinstalacja $d : kod $($p.ExitCode)") }
    }
    $a = '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', '/NOICONS', '/COMPONENTS="ClientComponent"',
         '/TASKS="CopyFbClientToSysTask,CopyFbClientAsGds32Task"', "/LOG=`"$(Join-Path (Split-Path $Instalator) 'instalacja-klient.log')`""
    $p = Start-Process $Instalator -ArgumentList $a -Wait -PassThru
    [void]$kroki.Add("instalacja klienta $Wersja (tylko klient): kod $($p.ExitCode)"); $Ansible.Changed = $true
  }

  $w.po = Get-V $k32
  # narzedzia administracyjne i serwer nie powinny zostac (ani z 2.5, ani z 3.x)
  # (-Include z -LiteralPath w PS 5.1 nie filtruje - zwracal wszystkie pliki; stad Where-Object)
  $w.narzedzia = @(Get-ChildItem -LiteralPath 'C:\Program Files\Firebird', 'C:\Program Files (x86)\Firebird' -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -in 'isql.exe', 'gbak.exe', 'gsec.exe', 'gfix.exe', 'fbserver.exe', 'firebird.exe' } | ForEach-Object FullName)
  # wlasne biblioteki klienta w katalogu KlinikaXP mialyby pierwszenstwo przed SysWOW64 (tylko bin - tam laduje klinika.exe)
  $w.dll_w_kxp = @(Get-ChildItem -LiteralPath (Join-Path $KxpDir 'bin') -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -in 'gds32.dll', 'fbclient.dll' } | ForEach-Object { "$($_.FullName) $($_.VersionInfo.FileVersion)" })

  # 2. test polaczenia: 32-bit PowerShell + SysWOW64\gds32.dll (to samo, co laduje klinika.exe)
  $test = @'
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @"
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
public static class Fb {
  [DllImport("gds32.dll")] static extern IntPtr isc_attach_database(IntPtr[] st, short l, byte[] db, ref IntPtr h, short dl, byte[] dpb);
  [DllImport("gds32.dll")] static extern IntPtr isc_detach_database(IntPtr[] st, ref IntPtr h);
  [DllImport("gds32.dll")] static extern int fb_interpret(byte[] buf, uint len, ref IntPtr pv);
  public static string Polacz(string db, string u, string p) {
    IntPtr[] st = new IntPtr[20]; IntPtr h = IntPtr.Zero;
    byte[] ub = Encoding.ASCII.GetBytes(u), pb = Encoding.UTF8.GetBytes(p), dbb = Encoding.Default.GetBytes(db);
    List<byte> d = new List<byte>(); d.Add(1); d.Add(28); d.Add((byte)ub.Length); d.AddRange(ub); d.Add(29); d.Add((byte)pb.Length); d.AddRange(pb);
    isc_attach_database(st, (short)dbb.Length, dbb, ref h, (short)d.Count, d.ToArray());
    if (st[0].ToInt32() == 1 && st[1].ToInt32() != 0) return "BLAD: " + Opis(st);
    isc_detach_database(st, ref h); return "OK";
  }
  static string Opis(IntPtr[] st) {
    GCHandle g = GCHandle.Alloc(st, GCHandleType.Pinned);
    try { IntPtr pv = g.AddrOfPinnedObject(); StringBuilder sb = new StringBuilder(); byte[] b = new byte[512]; int n;
          while ((n = fb_interpret(b, 512, ref pv)) > 0) sb.Append(Encoding.Default.GetString(b, 0, n)).Append(" ");
          return sb.ToString().Trim(); } finally { g.Free(); }
  }
}
"@
[Fb]::Polacz($env:M2_FB_BAZA, 'SYSDBA', $env:M2_FB_HASLO)
'@
  $env:M2_FB_BAZA = $Baza; $env:M2_FB_HASLO = $Haslo
  try {
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($test))
    $ErrorActionPreference = 'Continue'
    $o = & "$env:windir\SysWOW64\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -EncodedCommand $enc 2>&1 | ForEach-Object { "$_" }
    $ErrorActionPreference = 'Stop'
  } finally { Remove-Item Env:M2_FB_HASLO, Env:M2_FB_BAZA -ErrorAction SilentlyContinue }
  $w.polaczenie = (($o | Where-Object { $_ -match '\S' }) -join ' ').Trim()

  $bledy = @()
  if ($w.po -notlike "*$Wersja*") { $bledy += "SysWOW64\gds32.dll = $($w.po)" }
  if ($w.narzedzia.Count) { $bledy += "zostaly narzedzia/serwer Firebird: $($w.narzedzia -join ', ')" }
  if ($w.dll_w_kxp | Where-Object { $_ -notmatch [regex]::Escape($Wersja) }) { $bledy += "stara biblioteka w katalogu KlinikaXP: $($w.dll_w_kxp -join ', ')" }
  if ($w.polaczenie -ne 'OK') { $bledy += "brak polaczenia z baza: $($w.polaczenie)" }
  if ($bledy) { $w.stan = 'BLAD'; $w.opis = $bledy -join '; ' }
  else { $w.stan = $(if ($kroki.Count) { 'ZAINSTALOWANO' } else { 'AKTUALNY' }); $w.opis = 'klient ' + $w.po + ', polaczenie z baza OK' }
}
catch { $w.stan = 'BLAD'; $w.opis = "$($_.Exception.Message)" }
finally {
  $w.kroki = @($kroki)
  # adres MAC (do budzenia przy nastepnym przebiegu)
  $w.mac = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.MediaType -eq '802.3' } | ForEach-Object { $_.MacAddress -replace '-', ':' })
  $Ansible.Result = $w
}
