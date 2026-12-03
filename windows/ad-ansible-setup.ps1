<#
  AD Marcel2: konto svc-ansible + grupa M2-Ansible-Admins + GPO "M2 - WinRM Ansible".
  Uruchamiane na kontrolerze domeny jako SYSTEM (qm guest exec na M2RAD01) albo jako administrator domeny.
  Haslo svc-ansible na STDIN (pierwsza linia; z vaulta m2infratul: vault_svc_ansible_password) - uzywane tylko przy zakladaniu.

  GPO (Konfiguracja komputera):
   - WinRM: uruchamianie automatyczne + start (Preferencje -> Uslugi), AllowAutoConfig (IPv4 *), bez Basic i bez nieszyfrowanego
   - Zapora: TCP 5985 tylko z 10.1.1.11 (m2ransible01), profil Domena/Prywatny
   - Administratorzy (wbudowana): + M2-Ansible-Admins (Preferencje -> Grupy lokalne, Aktualizuj, nikogo nie usuwa)
  Polaczenia: OU RADIOWA, WOLOSKA i OU serwerow M2RAPP01/M2SRVAPP20; dziala TYLKO na komputerach z -Komputery
  (filtr zabezpieczen). Rozszerzenie na wszystkich: -Wszystkie (Uwierzytelnieni uzytkownicy = Zastosuj).
#>
param(
  [string[]]$Komputery = @('M2RAPP01', '4M49NZ1'),
  [switch]$Wszystkie
)
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory, GroupPolicy
$d = Get-ADDomain
$gpoName = 'M2 - WinRM Ansible'
$ansibleIp = '10.1.1.11'
$out = New-Object Collections.Generic.List[string]

# ---- grupa i konto
$g = Get-ADGroup -Filter "SamAccountName -eq 'M2-Ansible-Admins'"
if (-not $g) {
  $g = New-ADGroup -Name 'M2-Ansible-Admins' -SamAccountName 'M2-Ansible-Admins' -GroupScope Global -GroupCategory Security `
         -Path $d.UsersContainer -Description 'Ansible m2ransible01: lokalni Administratorzy (GPO M2 - WinRM Ansible)' -PassThru
  $out.Add('grupa M2-Ansible-Admins: utworzona')
} else { $out.Add('grupa M2-Ansible-Admins: jest') }

$u = Get-ADUser -Filter "SamAccountName -eq 'svc-ansible'"
if (-not $u) {
  $pw = [Console]::In.ReadLine()
  if (-not $pw -or $pw.Length -lt 32) { throw "brak hasla svc-ansible na STDIN" }
  New-ADUser -Name 'svc-ansible' -SamAccountName 'svc-ansible' -UserPrincipalName "svc-ansible@$($d.DNSRoot)" -Path $d.UsersContainer `
    -DisplayName 'svc-ansible (Ansible m2ransible01)' -Description 'Konto serwisowe Ansible/Semaphore m2ransible01 (WinRM). Haslo tylko w vaulcie m2infratul.' `
    -AccountPassword (ConvertTo-SecureString $pw -AsPlainText -Force) -Enabled $true -PasswordNeverExpires $true -CannotChangePassword $true -AccountNotDelegated $true
  $pw = $null
  $out.Add('konto svc-ansible: utworzone')
} else { $out.Add('konto svc-ansible: jest (haslo bez zmian)') }
if (-not (Get-ADGroupMember $g | Where-Object SamAccountName -eq 'svc-ansible')) { Add-ADGroupMember -Identity $g -Members 'svc-ansible' }

# ---- GPO
$gpo = Get-GPO -Name $gpoName -ErrorAction SilentlyContinue
if (-not $gpo) { $gpo = New-GPO -Name $gpoName -Comment "WinRM 5985 dla Ansible ($ansibleIp, konto svc-ansible przez M2-Ansible-Admins). Repo m2infratul windows/ad-ansible-setup.ps1"; $out.Add("GPO: utworzone $($gpo.Id)") }
else { $out.Add("GPO: jest $($gpo.Id)") }
$id = $gpo.Id

$k = 'HKLM\Software\Policies\Microsoft\Windows\WinRM\Service'
Set-GPRegistryValue -Guid $id -Key $k -ValueName AllowAutoConfig -Type DWord -Value 1 | Out-Null
Set-GPRegistryValue -Guid $id -Key $k -ValueName IPv4Filter -Type String -Value '*' | Out-Null
Set-GPRegistryValue -Guid $id -Key $k -ValueName AllowUnencryptedTraffic -Type DWord -Value 0 | Out-Null
Set-GPRegistryValue -Guid $id -Key $k -ValueName AllowBasic -Type DWord -Value 0 | Out-Null

$store = "$($d.DNSRoot)\$gpoName"
if (-not (Get-NetFirewallRule -PolicyStore $store -Name 'M2-WinRM-Ansible' -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -PolicyStore $store -Name 'M2-WinRM-Ansible' -DisplayName 'WinRM Ansible (m2ransible01)' -Direction Inbound `
    -Protocol TCP -LocalPort 5985 -RemoteAddress $ansibleIp -Action Allow -Profile Domain, Private | Out-Null
  $out.Add('zapora: regula TCP 5985 z ' + $ansibleIp)
}

# ---- Preferencje: usluga WinRM + grupa Administratorzy (pliki XML w SYSVOL)
$sysvol = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\Parameters').SysVol
$pol = Join-Path $sysvol "$($d.DNSRoot)\Policies\{$id}"
$now = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$utf8 = New-Object Text.UTF8Encoding $true
$dir = Join-Path $pol 'Machine\Preferences\Services'; New-Item -ItemType Directory -Force $dir | Out-Null
[IO.File]::WriteAllText((Join-Path $dir 'Services.xml'), @"
<?xml version="1.0" encoding="utf-8"?>
<NTServices clsid="{2CFB484A-4E96-4b5d-A0B6-093D2F91E6AE}"><NTService clsid="{AB6F0B67-341F-4e51-92F9-005FBFBA1A43}" name="WinRM" image="2" changed="$now" uid="{$(([guid]::NewGuid()).ToString().ToUpper())}"><Properties startupType="AUTOMATIC" serviceName="WinRM" serviceAction="START" timeout="30"/></NTService></NTServices>
"@, $utf8)
$dir = Join-Path $pol 'Machine\Preferences\Groups'; New-Item -ItemType Directory -Force $dir | Out-Null
[IO.File]::WriteAllText((Join-Path $dir 'Groups.xml'), @"
<?xml version="1.0" encoding="utf-8"?>
<Groups clsid="{3125E937-EB16-4b4c-9934-544FC6D24D26}"><Group clsid="{6D4A79E4-529C-4481-ABD0-F5BD7EA93BA7}" name="Administrators (built-in)" image="2" changed="$now" uid="{$(([guid]::NewGuid()).ToString().ToUpper())}"><Properties action="U" newName="" description="" deleteAllUsers="0" deleteAllGroups="0" removeAccounts="0" groupSid="S-1-5-32-544" groupName="Administrators (built-in)"><Members><Member name="$($d.NetBIOSName)\M2-Ansible-Admins" action="ADD" sid="$($g.SID.Value)"/></Members></Properties></Group></Groups>
"@, $utf8)

# rozszerzenia (CSE) + wersja, zeby klienci przetworzyli preferencje
$ad = [adsi]"LDAP://CN={$id},CN=Policies,CN=System,$($d.DistinguishedName)"
$map = @{}
foreach ($m in [regex]::Matches("$($ad.gPCMachineExtensionNames)", '\[([^\]]+)\]')) {
  $gs = @([regex]::Matches($m.Groups[1].Value, '\{[^}]+\}') | ForEach-Object { $_.Value.ToUpper() })
  $map[$gs[0]] = @($gs | Select-Object -Skip 1)
}
foreach ($p in @(@('{91FBB303-0CD5-4055-BF42-E512A681B325}', '{CC5746A9-9B74-4BE5-AE2E-64379C86E0E4}'),     # Uslugi
                 @('{17D89FEC-5C44-4972-B12D-241CAEF74509}', '{79F92669-4224-476C-9C5C-6EFB4D87DF4A}'))) {  # Grupy lokalne
  $map[$p[0]] = @(@($map[$p[0]]) + $p[1] | Where-Object { $_ } | Select-Object -Unique)
}
$ext = ($map.Keys | Sort-Object | ForEach-Object { '[' + $_ + (($map[$_] | Sort-Object) -join '') + ']' }) -join ''
$ad.Put('gPCMachineExtensionNames', $ext)
$ver = [int]$ad.versionNumber.Value + 1
$ad.Put('versionNumber', $ver); $ad.SetInfo()
$ini = Join-Path $pol 'GPT.INI'
(Get-Content $ini) -replace '^Version=\d+', "Version=$ver" | Set-Content $ini -Encoding ASCII
$out.Add("GPO: preferencje (WinRM, Administratorzy) zapisane, wersja $ver")

# ---- filtr zabezpieczen
$auth = (New-Object Security.Principal.SecurityIdentifier 'S-1-5-11').Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
if ($Wszystkie) {
  Set-GPPermission -Guid $id -TargetName $auth -TargetType Group -PermissionLevel GpoApply | Out-Null
  $out.Add("filtr: wszyscy ($auth = Zastosuj)")
} else {
  Set-GPPermission -Guid $id -TargetName $auth -TargetType Group -PermissionLevel GpoRead -Replace | Out-Null
  foreach ($c in $Komputery) { Set-GPPermission -Guid $id -TargetName $c -TargetType Computer -PermissionLevel GpoApply | Out-Null }
  $out.Add("filtr: tylko $($Komputery -join ', ') ($auth = tylko odczyt)")
}

# ---- polaczenia
$targets = @("OU=RADIOWA,OU=!COMPUTERS,$($d.DistinguishedName)", "OU=WOLOSKA,OU=!COMPUTERS,$($d.DistinguishedName)")
foreach ($s in 'M2RAPP01', 'M2SRVAPP20') { $dn = (Get-ADComputer $s).DistinguishedName; $targets += $dn.Substring($dn.IndexOf(',') + 1) }
foreach ($t in ($targets | Select-Object -Unique)) {
  if (-not ((Get-GPInheritance -Target $t).GpoLinks | Where-Object DisplayName -eq $gpoName)) { New-GPLink -Guid $id -Target $t -LinkEnabled Yes | Out-Null; $out.Add("polaczono: $t") }
  else { $out.Add("polaczone juz: $t") }
}

$u = Get-ADUser svc-ansible -Properties PasswordNeverExpires, CannotChangePassword, AccountNotDelegated, PasswordLastSet, MemberOf
$out.Add("svc-ansible: UPN $($u.UserPrincipalName), wlaczone $($u.Enabled), nie wygasa $($u.PasswordNeverExpires), nie moze zmienic $($u.CannotChangePassword), bez delegacji $($u.AccountNotDelegated), haslo ustawione $($u.PasswordLastSet)")
$out.Add("CSE: $ext")
$out
