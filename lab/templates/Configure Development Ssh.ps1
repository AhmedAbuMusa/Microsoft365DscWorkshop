$ErrorActionPreference = 'Stop'
$publicKey = '__SSH_PUBLIC_KEY__'
$vpnRange = '__VPN_CLIENT_CIDR__'
$userName = 'developer'

function Initialize-DevelopmentSshHostKeys
{
    $keygen = Start-Process -FilePath "$env:WINDIR\System32\OpenSSH\ssh-keygen.exe" `
        -ArgumentList '-A' -NoNewWindow -Wait -PassThru -ErrorAction Stop
    if ($keygen.ExitCode -ne 0) { throw "OpenSSH host key initialization failed with exit code $($keygen.ExitCode)." }
}

if (-not (Get-LocalUser -ErrorAction Stop | Where-Object Name -EQ $userName))
{
    $password = ConvertTo-SecureString (([guid]::NewGuid().ToString('N')) + 'aA1!') -AsPlainText -Force
    try { New-LocalUser -Name $userName -Password $password -PasswordNeverExpires -Description 'Private development SSH account' -ErrorAction Stop | Out-Null }
    finally { $password.Dispose() }
}
$user = Get-LocalUser -Name $userName -ErrorAction Stop
if (Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | Where-Object SID -EQ $user.SID)
{
    throw 'The developer account is an administrator. Remove that membership before configuring SSH.'
}
$usersGroup = Get-LocalGroup -SID 'S-1-5-32-545' -ErrorAction Stop
if (-not (Get-LocalGroupMember -Group $usersGroup -ErrorAction Stop | Where-Object SID -EQ $user.SID))
{
    Add-LocalGroupMember -Group $usersGroup -Member $user -ErrorAction Stop
}
$capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' -ErrorAction Stop
if ($capability.State -ne 'Installed')
{
    Add-WindowsCapability -Online -Name $capability.Name -ErrorAction Stop | Out-Null
}
$profileKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$($user.SID.Value)"
if (-not (Test-Path -LiteralPath $profileKey))
{
    Add-Type @'
using System.Runtime.InteropServices;
using System.Text;
public static class DevelopmentUserProfile {
    [DllImport("userenv.dll", CharSet = CharSet.Unicode)]
    public static extern int CreateProfile(string sid, string name, StringBuilder path, uint size);
}
'@
    $profilePath = [Text.StringBuilder]::new(260)
    $result = [DevelopmentUserProfile]::CreateProfile($user.SID.Value, $userName, $profilePath, 260)
    if ($result -ne 0) { throw "Creating the development user profile failed: $result." }
}
$userProfilePath = Get-ItemPropertyValue -LiteralPath $profileKey -Name ProfileImagePath -ErrorAction Stop
$sshDirectory = Join-Path $userProfilePath '.ssh'
$null = New-Item -ItemType Directory -Path $sshDirectory -Force
Set-Content -LiteralPath (Join-Path $sshDirectory 'authorized_keys') -Value $publicKey -Encoding ascii -ErrorAction Stop
$acl = [Security.AccessControl.DirectorySecurity]::new()
$acl.SetAccessRuleProtection($true, $false)
$acl.SetOwner($user.SID)
foreach ($sid in @($user.SID, [Security.Principal.SecurityIdentifier]::new('S-1-5-18')))
{
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
}
Set-Acl -LiteralPath $sshDirectory -AclObject $acl -ErrorAction Stop
$keyAcl = [Security.AccessControl.FileSecurity]::new()
$keyAcl.SetAccessRuleProtection($true, $false)
$keyAcl.SetOwner($user.SID)
foreach ($sid in @($user.SID, [Security.Principal.SecurityIdentifier]::new('S-1-5-18')))
{
    $keyAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
}
Set-Acl -LiteralPath (Join-Path $sshDirectory 'authorized_keys') -AclObject $keyAcl -ErrorAction Stop

$configPath = Join-Path $env:ProgramData 'ssh\sshd_config'
if (Test-Path -LiteralPath $configPath)
{
    Copy-Item -LiteralPath $configPath -Destination "$configPath.before-development-vm" -Force -ErrorAction Stop
}
@"
Port 22
PubkeyAuthentication yes
PasswordAuthentication no
PermitEmptyPasswords no
AllowUsers developer
AuthorizedKeysFile .ssh/authorized_keys
Subsystem sftp sftp-server.exe
"@ | Set-Content -LiteralPath $configPath -Encoding ascii -ErrorAction Stop
Initialize-DevelopmentSshHostKeys
& "$env:WINDIR\System32\OpenSSH\sshd.exe" -t -f $configPath
if ($LASTEXITCODE -ne 0) { throw 'OpenSSH configuration validation failed.' }
Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue |
    Disable-NetFirewallRule -ErrorAction Stop
Get-NetFirewallRule -Name 'DevelopmentSshFromVpn' -ErrorAction SilentlyContinue |
    Remove-NetFirewallRule -ErrorAction Stop
New-NetFirewallRule -Name 'DevelopmentSshFromVpn' -DisplayName 'Private development SSH from VPN only' `
    -Direction Inbound -Action Allow -Protocol TCP -LocalPort 22 -RemoteAddress $vpnRange -ErrorAction Stop | Out-Null
if (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\OpenSSH'))
{
    $null = New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -ErrorAction Stop
}
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell `
    -Value "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -PropertyType String -Force -ErrorAction Stop | Out-Null
Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop
Restart-Service -Name sshd -ErrorAction Stop
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0 -ErrorAction Stop
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name UserAuthentication -Value 1 -ErrorAction Stop
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' -Name SecurityLayer -Value 2 -ErrorAction Stop
Get-NetFirewallRule -Name 'RemoteDesktop*' -ErrorAction SilentlyContinue | Disable-NetFirewallRule -ErrorAction Stop
Get-NetFirewallRule -Name 'DevelopmentRdpFromVpn' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop
New-NetFirewallRule -Name 'DevelopmentRdpFromVpn' -DisplayName 'Private development RDP from VPN only' `
    -Direction Inbound -Action Allow -Protocol TCP -LocalPort 3389 -RemoteAddress $vpnRange -ErrorAction Stop | Out-Null
Set-Service -Name TermService -StartupType Automatic -ErrorAction Stop
Restart-Service -Name TermService -Force -ErrorAction Stop
Remove-Item -LiteralPath $PSCommandPath -ErrorAction Stop
