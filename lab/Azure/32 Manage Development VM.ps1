[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Provision','Start','Stop','Connection','Preserve','Restore','Remove','DeleteSavedDisk','SshSetup','Repair')]
    [string]$Action,
    [string]$SshPublicKey,
    [string]$SavedDiskName,
    [switch]$SshClientDetails
)

$ErrorActionPreference = 'Stop'
$localWindowsKey = $null
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$modulePath = Join-Path $root 'output\RequiredModules'
$env:PSModulePath = "$modulePath$([IO.Path]::PathSeparator)$env:PSModulePath"
$versions = Import-PowerShellDataFile -Path (Join-Path $root 'RequiredModules.psd1')
Import-Module powershell-yaml -RequiredVersion $versions['powershell-yaml'] -ErrorAction Stop
. (Join-Path $root 'lab\InteractiveInput.ps1')
. "$PSScriptRoot\DevelopmentVm.ps1"

if ($SshClientDetails)
{
    if ($Action -or $SshPublicKey -or $SavedDiskName) { throw 'SSH client details cannot be combined with a lifecycle action.' }
    $details = Get-M365DscDevelopmentConfiguration -Root $root
    Write-Output $details.PrivateIp
    return
}

if (-not $Action)
{
    Write-Host @'
Dedicated private development VM (never an Azure DevOps worker)
  [1] Provision a new Windows VM and Entra-authenticated point-to-site VPN
  [2] Start
  [3] Stop / deallocate (VPN Gateway and storage remain billable)
  [4] Connection instructions
  [5] Deprovision, preserving an independent recovery OS disk
  [6] Restore from a previously saved OS disk
  [7] Deprovision, deleting the active OS disk and all active infrastructure
  [8] Delete an individually selected saved recovery OS disk
  [9] Configure SSH for an existing VM using an already-authorized key
  [10] Repair the existing VM's private SSH extension
'@
    $actions = @('Provision','Start','Stop','Connection','Preserve','Restore','Remove','DeleteSavedDisk','SshSetup','Repair')
    $choice = Read-M365DscValidatedInput -Prompt 'Development action' -Rules 'Choose 1-10.' `
        -Validate { param($Value) if ($Value -notmatch '^([1-9]|10)$') { 'Choose a displayed development action.' } }
    $Action = $actions[[int]$choice - 1]
}
$config = Get-M365DscDevelopmentConfiguration -Root $root
Write-Host "First configured environment: $($config.Environment) ($($config.TenantName)); group: $($config.Group)."
if (-not $PSCmdlet.ShouldProcess("$($config.Group) in $($config.Environment) / $($config.TenantName)", $Action)) { return }

foreach ($module in 'Az.Accounts','Az.Resources','Az.Compute')
{
    Import-Module $module -RequiredVersion $versions[$module] -ErrorAction Stop
}
Import-Module "$PSScriptRoot\AzHelpers.psm1" -Force -ErrorAction Stop
Import-Module (Join-Path $root 'lab\Secrets\Kdbx\Store.psm1') -ErrorAction Stop
Open-M365DscSecretStore -ExistingOnly
$deploymentId = [string](Get-M365DscDeploymentId)
if (-not $deploymentId) { throw 'KDBX has no deployment identity; no Azure changes were made.' }
$tags = @{
    Project = $config.Project
    Environment = $config.Environment
    ManagedBy = 'M365DscWorkshop'
    Purpose = 'DevelopmentWorkstation'
    DeploymentId = $deploymentId
}
$targetRecord = "DevelopmentVm/$($config.Project)/Target"
$target = if (Test-M365DscSecret -Name $targetRecord) { Get-M365DscDevelopmentSecretJson -Name $targetRecord }
if ($target -and ($target.Environment -ne $config.Environment -or $target.AzTenantName -ne $config.TenantName))
{
    throw 'The first Azure.yml environment changed since development VM provisioning. Restore its original target before managing or removing those resources.'
}
$environmentRecord = "Environment/$($config.Environment)"
if (Test-M365DscSecret -Name $environmentRecord)
{
    $environmentMetadata = Get-M365DscDevelopmentSecretJson -Name $environmentRecord
    if ($environmentMetadata.AzTenantName -ne $config.TenantName -or
        ($target -and ($target.AzTenantId -ne $environmentMetadata.AzTenantId -or
            $target.AzSubscriptionId -ne $environmentMetadata.AzSubscriptionId)))
    {
        throw 'KDBX development target and configured environment metadata conflict. No Azure changes were made.'
    }
    $target = $environmentMetadata
}
if ($target -and (-not [guid]::TryParse([string]$target.AzTenantId, [ref]([guid]::Empty)) -or
    -not [guid]::TryParse([string]$target.AzSubscriptionId, [ref]([guid]::Empty))))
{
    throw 'KDBX development tenant/subscription metadata is invalid.'
}
while ($true)
{
    try
    {
        $connect = @{ TenantName = $config.TenantName }
        if ($target) { $connect.SubscriptionId = $target.AzSubscriptionId }
        $context = Connect-M365DscEnvironmentContext @connect
        if ($target -and ($context.Tenant.Id -ne $target.AzTenantId -or $context.Subscription.Id -ne $target.AzSubscriptionId))
        {
            throw 'The authenticated Azure context does not match the saved development target.'
        }
        break
    }
    catch
    {
        if (Test-M365DscInputCancellation -ErrorRecord $_) { throw }
        Confirm-M365DscInputRetry -Message "Development Azure sign-in failed: $($_.Exception.Message) Retry with an account that can access this tenant/subscription."
        Clear-AzContext -Scope Process -Force -ErrorAction Stop
    }
}
if ($context.Environment.Name -ne 'AzureCloud')
{
    throw 'The development VPN configuration currently supports public Azure only.'
}
Set-M365DscSecretJson -Name $targetRecord -Value @{
    Environment = $config.Environment
    AzTenantName = $config.TenantName
    AzTenantId = [string]$context.Tenant.Id
    AzSubscriptionId = [string]$context.Subscription.Id
}
Write-Host "Tenant: $($context.Tenant.Id); subscription: $($context.Subscription.Id)."
if ($Action -eq 'Repair')
{
    $group = Get-M365DscDevelopmentGroup -Name $config.Group
    if (-not $group) { throw 'No existing development resource group was found. No repair was attempted.' }
    Assert-M365DscDevelopmentOwnership -Resource $group -Tags $tags
    $repairVm = Get-AzVM -ResourceGroupName $config.Group -Name "$($config.Prefix)-vm" -ErrorAction Stop
    if (-not $repairVm) { throw 'No existing development VM was found. No repair was attempted.' }
    Assert-M365DscDevelopmentOwnership -Resource $repairVm -Tags $tags
}
else { Assert-M365DscDevelopmentGroup -Configuration $config -Tags $tags }

if ($Action -in 'Provision','Restore','SshSetup','Repair')
{
    if ($Action -notin 'SshSetup','Repair' -and -not (Get-Command bicep -ErrorAction SilentlyContinue))
    {
        $bicepDirectory = Join-Path $env:LOCALAPPDATA 'Programs\Bicep CLI'
        if (Test-Path -LiteralPath (Join-Path $bicepDirectory 'bicep.exe') -PathType Leaf)
        {
            $env:PATH = "$bicepDirectory$([IO.Path]::PathSeparator)$env:PATH"
        }
        if (-not (Get-Command bicep -ErrorAction SilentlyContinue))
        {
            throw 'Bicep CLI is required. Install Microsoft.Bicep or run bootstrap prerequisite preparation, then retry.'
        }
    }
    $existing = @()
    if (Get-M365DscDevelopmentGroup -Name $config.Group)
    {
        $existing = @(Get-AzVM -ResourceGroupName $config.Group -ErrorAction Stop | Where-Object Name -EQ "$($config.Prefix)-vm")
    }
    if ($existing.Count -and $Action -notin 'SshSetup','Repair') { throw 'The development VM already exists. Use Start/Connection, Repair for a failed SSH extension, or deprovision it before creating another VM.' }
    if (-not $existing.Count -and $Action -eq 'SshSetup') { throw 'No existing development VM was found. Provision or restore it before configuring its client connection.' }
    if (-not $existing.Count -and $Action -eq 'Repair') { throw 'No existing development VM was found. No repair was attempted.' }
    if (-not $SshPublicKey)
    {
        Write-Host @'
SSH client setup:
  [1] This Windows machine: use a local key and configure SSH
  [2] Mac: show the Mac-local setup commands
  [3] Use an existing public key from another client
'@
        $client = Read-M365DscValidatedInput -Prompt 'SSH client' -Rules 'Choose 1, 2 or 3. Your private key stays on your client device.' `
            -Validate { param($Value) if ($Value -notin '1','2','3') { 'Choose 1, 2 or 3.' } }
        switch ($client)
        {
            '1' {
                if ($env:SSH_CONNECTION -or $env:SSH_CLIENT)
                {
                    throw 'This is an SSH session on a remote Windows machine, not your client. Run the menu on the Windows client itself, or choose Mac/manual public key.'
                }
                $null = Read-M365DscValidatedInput -Prompt 'Confirm Windows client' `
                    -Rules 'Type LOCAL only if this Windows session is running on the PC you will use as the SSH client, not a remote server.' `
                    -Validate { param($Value) if ($Value -cne 'LOCAL') { 'Type LOCAL or cancel; do not generate your client key on a remote server.' } }
                $localWindowsKey = Join-Path $HOME '.ssh\m365dsc-development-ed25519'
                if ($Action -eq 'SshSetup')
                {
                    if (-not (Test-Path -LiteralPath $localWindowsKey -PathType Leaf) -or
                        -not (Test-Path -LiteralPath "$localWindowsKey.pub" -PathType Leaf))
                    {
                        throw 'No existing Windows key pair was found. This operation does not generate or authorize new keys on an existing VM.'
                    }
                    $null = Read-M365DscValidatedInput -Prompt 'Confirm previously authorized key' `
                        -Rules 'Type AUTHORIZED only if this Windows public key is already installed on the development VM. This operation does not change VM access.' `
                        -Validate { param($Value) if ($Value -cne 'AUTHORIZED') { 'Type AUTHORIZED or cancel.' } }
                }
                while ($true)
                {
                    try
                    {
                        $SshPublicKey = Initialize-M365DscWindowsDevelopmentKey -KeyPath $localWindowsKey
                        $configPath = Join-Path (Split-Path $localWindowsKey -Parent) 'config'
                        Set-M365DscDevelopmentSshConfig -ConfigPath $configPath -KeyPath $localWindowsKey -PrivateIp $config.PrivateIp
                        break
                    }
                    catch
                    {
                        if (Test-M365DscInputCancellation -ErrorRecord $_) { throw }
                        Confirm-M365DscInputRetry -Message "Windows SSH setup failed: $($_.Exception.Message) Resolve the issue and retry, or cancel."
                    }
                }
                Write-Host "Prepared Windows SSH config at '$configPath'; it remains if provisioning is cancelled."
            }
            '2' {
                $launcherAction = if ($Action -eq 'SshSetup') { 'Configure' } else { $Action }
                Write-Host (Get-M365DscMacLaunchCommand -Root $root -Action $launcherAction -SshConnection $env:SSH_CONNECTION)
                return
            }
            '3' {
                $SshPublicKey = Read-M365DscValidatedInput -Prompt 'Client SSH public key' `
                    -Rules 'Paste only the .pub contents. The private key must stay on the client.' `
                    -Validate { param($Value) try { $null = ConvertTo-M365DscDevelopmentPublicKey -Value $Value } catch { $_.Exception.Message } }
            }
        }
    }
    $SshPublicKey = ConvertTo-M365DscDevelopmentPublicKey -Value $SshPublicKey
    if ($Action -eq 'SshSetup')
    {
        Write-Warning 'This setup does not add or verify the public key on the VM. SSH works only if this key was already authorized there.'
        $Action = 'Connection'
    }
}

if ($Action -eq 'Repair')
{
    $null = Read-M365DscValidatedInput -Prompt 'Development SSH repair approval' `
        -Rules "Type REPAIR $($config.Group) to rerun the SSH/RDP setup on the existing VM. This replaces the developer authorized key with the supplied public key; the VM and network are not deleted." `
        -Validate { param($Value) if ($Value -cne "REPAIR $($config.Group)") { "Type REPAIR $($config.Group) or cancel." } }
    Repair-M365DscDevelopmentSshExtension -Configuration $config -Vm $repairVm -Tags $tags -PublicKey $SshPublicKey -Root $root
    Write-Host 'SSH extension succeeded. Applying the OS disk network restrictions...'
    $diskUpdate = New-AzDiskUpdateConfig -Tag $tags -NetworkAccessPolicy DenyAll -PublicNetworkAccess Disabled -ErrorAction Stop
    $null = Update-AzDisk -ResourceGroupName $config.Group -DiskName "$($config.Prefix)-vm-osdisk" -DiskUpdate $diskUpdate -ErrorAction Stop
    $Action = 'Connection'
}

if ($Action -in 'Provision','Restore')
{
    $sourceDiskId = ''
    $locations = @(Get-AzLocation -ErrorAction Stop | Where-Object {
        $_.Location -eq ($config.Location -replace '\s','') -or $_.DisplayName -eq $config.Location
    })
    if ($locations.Count -ne 1) { throw "Cannot resolve development region '$($config.Location)'." }
    $location = $locations[0].Location
    if ($Action -eq 'Restore')
    {
        $diskGroup = Get-M365DscDevelopmentGroup -Name $config.DiskGroup
        if (-not $diskGroup) { throw 'No saved development disk group exists.' }
        Assert-M365DscDevelopmentOwnership -Resource $diskGroup -Tags $tags
        $disks = @(Get-AzDisk -ResourceGroupName $config.DiskGroup -ErrorAction Stop | Where-Object {
            $_.Tags -and $_.Tags['RecoveryDisk'] -eq 'true'
        })
        if (-not $disks.Count) { throw 'No saved development disks exist.' }
        $disks | Select-Object Name, Location, DiskSizeGB, TimeCreated, ProvisioningState | Format-Table -AutoSize | Out-Host
        $SavedDiskName = Read-M365DscValidatedInput -Prompt 'Saved OS disk name' -InitialValue $SavedDiskName `
            -Rules 'Enter an exact disk name from the displayed dedicated recovery group.' `
            -Validate { param($Value) if ($Value -notin $disks.Name) { 'Choose one of the displayed saved disk names.' } }
        $disk = $disks | Where-Object Name -EQ $SavedDiskName
        Assert-M365DscDevelopmentRecoveryDisk -Disk $disk -Configuration $config -Tags $tags -Location $location
        $sourceDiskId = $disk.Id
    }
    Write-Warning "VM, VpnGw1AZ VPN Gateway, NAT, public gateway/egress IPs and disks incur charges. Stopping the VM does NOT stop gateway, NAT, IP or storage charges. Provisioning can take 45 minutes or longer."
    Write-Host "VNet: $($config.VnetAddressPrefix); VPN clients: $($config.VpnClientAddressPrefix). Neither may overlap your Mac, on-premises, worker or connected networks."
    $sshCommand = New-M365DscDevelopmentSshCommand -Root $root -PublicKey $SshPublicKey -VpnClientAddressPrefix $config.VpnClientAddressPrefix
    $null = Read-M365DscValidatedInput -Prompt 'Provisioning approval' `
        -Rules 'Verify network ranges and ongoing costs, then type PROVISION. No public SSH/RDP endpoint or worker identity is created.' `
        -Validate { param($Value) if ($Value -cne 'PROVISION') { 'Type PROVISION after checking address ranges and ongoing costs, or cancel.' } }
    Write-Host 'Checking Azure resource provider registration...'
    Initialize-M365DscResourceProvider -SubscriptionId $context.Subscription.Id -ProviderNamespace 'Microsoft.Compute','Microsoft.Network' -ErrorAction Stop
    Write-Host 'Preparing the development resource group and deployment credentials...'
    if (-not (Get-M365DscDevelopmentGroup -Name $config.Group))
    {
        $null = New-AzResourceGroup -Name $config.Group -Location $location -Tag $tags -ErrorAction Stop
    }
    $passwordName = "DevelopmentVm/$($config.Project)/AdminPassword"
    if ($Action -eq 'Provision' -and -not (Test-M365DscSecret -Name $passwordName))
    {
        $newPassword = ConvertTo-SecureString (([Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))) + 'aA1!') -AsPlainText -Force
        try { Set-M365DscSecret -Name $passwordName -Value $newPassword }
        finally { $newPassword.Dispose() }
    }
    $password = if ($Action -eq 'Provision') { Get-M365DscSecret -Name $passwordName }
        else { [securestring]::new() }
    try
    {
        $deployment = @{
            Name = 'private-development-vm'
            Tag = $tags
            ResourceGroupName = $config.Group
            TemplateFile = (Join-Path $root 'lab\templates\developmentVm.bicep')
            TemplateParameterObject = @{
                location = $location
                namePrefix = $config.Prefix
                vmSize = $config.VmSize
                tenantId = [string]$context.Tenant.Id
                vnetAddressPrefix = $config.VnetAddressPrefix
                vpnClientAddressPrefix = $config.VpnClientAddressPrefix
                sshCommand = $sshCommand
                tags = $tags
                adminPassword = $password
                sourceDiskId = $sourceDiskId
            }
        }
        $result = Invoke-M365DscResourceGroupDeployment -DeploymentParameters $deployment -SubscriptionId $context.Subscription.Id -ShowProgress
        if ($result.ProvisioningState -ne 'Succeeded') { throw 'Development VM deployment did not succeed. Inspect the resource group deployment before retrying.' }
        Write-Host 'Deployment succeeded. Applying the OS disk network restrictions...'
        $diskUpdate = New-AzDiskUpdateConfig -Tag $tags -NetworkAccessPolicy DenyAll -PublicNetworkAccess Disabled -ErrorAction Stop
        $null = Update-AzDisk -ResourceGroupName $config.Group -DiskName "$($config.Prefix)-vm-osdisk" -DiskUpdate $diskUpdate -ErrorAction Stop
    }
    finally { $password.Dispose() }
    $Action = 'Connection'
}

switch ($Action)
{
    'Start' {
        $null = Start-AzVM -ResourceGroupName $config.Group -Name "$($config.Prefix)-vm" -ErrorAction Stop
        $status = Get-AzVM -ResourceGroupName $config.Group -Name "$($config.Prefix)-vm" -Status -ErrorAction Stop
        if ('PowerState/running' -notin $status.Statuses.Code) { throw 'The development VM did not reach running state.' }
        Write-Host 'Development VM started.'
    }
    'Stop' {
        $null = Stop-AzVM -ResourceGroupName $config.Group -Name "$($config.Prefix)-vm" -Force -ErrorAction Stop
        $status = Get-AzVM -ResourceGroupName $config.Group -Name "$($config.Prefix)-vm" -Status -ErrorAction Stop
        if ('PowerState/deallocated' -notin $status.Statuses.Code) { throw 'The development VM did not reach deallocated state.' }
        Write-Host 'Development VM deallocated. VPN Gateway, NAT, public IP and disk charges continue; use Preserve/Remove to remove the active infrastructure.'
    }
    'Connection' {
        $vm = Get-AzVM -ResourceGroupName $config.Group -Name "$($config.Prefix)-vm" -ErrorAction Stop
        if ($vm.NetworkProfile.NetworkInterfaces.Count -ne 1) { throw 'Expected exactly one private development NIC.' }
        $nic = Get-AzResource -ResourceId $vm.NetworkProfile.NetworkInterfaces[0].Id -ExpandProperties -ErrorAction Stop
        $privateIp = [string]$nic.Properties.ipConfigurations[0].properties.privateIPAddress
        if (-not $privateIp) { throw 'The development NIC has no private address.' }
        if ($localWindowsKey)
        {
            $configPath = Join-Path (Split-Path $localWindowsKey -Parent) 'config'
            Set-M365DscDevelopmentSshConfig -ConfigPath $configPath -KeyPath $localWindowsKey -PrivateIp $privateIp
            Write-Host "Windows SSH configuration updated in '$configPath'. After connecting to the VPN, use: ssh m365dsc-development"
        }
        Write-Host @"
1. Install the current Microsoft Azure VPN Client on your Windows or Mac client.
2. In Azure portal, open '$($config.Prefix)-vpn' in '$($config.Group)' > Point-to-site configuration > Download VPN client.
3. Extract the ZIP and import AzureVPN/azurevpnconfig.xml into Azure VPN Client. Sign in to $($config.TenantName) and connect.
4. On your client: ssh developer@$privateIp
   For a nondefault key add: -i ~/.ssh/<your-private-key>
   The Mac launcher uses: ssh -i ~/.ssh/m365dsc-development-ed25519 developer@$privateIp
5. In VS Code, use Remote - SSH with that host. Verify the SSH host key through Azure Run Command/portal before accepting it.
6. For elevated Windows maintenance/preparation, use an RDP client over the same VPN, to $privateIp as .\devadmin. RDP requires NLA and is also VPN-only.

The standard developer account is not an administrator. The separate devadmin password is in KDBX: DevelopmentVm/$($config.Project)/AdminPassword (fresh installations).
No source checkout, KDBX, private SSH key or Azure DevOps worker identity was copied to the VM.
Install Git and the repository-required PowerShell version separately, clone the provisioning repository, then run its local preparation.
VPN MFA/Conditional Access and least-privilege tenant access must be configured by your tenant administrator; deployment alone does not establish S360 compliance.
VM: $($vm.Id)
"@
    }
    { $_ -in 'Remove','Preserve' } {
        $approval = if ($Action -eq 'Preserve') { "PRESERVE $($config.Group)" } else { "DELETE $($config.Group)" }
        $null = Read-M365DscValidatedInput -Prompt 'Development teardown approval' -Rules "Type $approval. Saved recovery disks in the separate disk group are retained." `
            -Validate { param($Value) if ($Value -cne $approval) { "Type $approval exactly, or cancel." } }
        Remove-M365DscDevelopmentGroup -Configuration $config -Tags $tags -Preserve:($Action -eq 'Preserve')
    }
    'DeleteSavedDisk' {
        $diskGroup = Get-M365DscDevelopmentGroup -Name $config.DiskGroup
        if (-not $diskGroup) { throw 'No saved development disk group exists.' }
        Assert-M365DscDevelopmentOwnership -Resource $diskGroup -Tags $tags
        $disks = @(Get-AzDisk -ResourceGroupName $config.DiskGroup -ErrorAction Stop)
        $disks | Select-Object Name, Location, DiskSizeGB | Format-Table -AutoSize | Out-Host
        $SavedDiskName = Read-M365DscValidatedInput -Prompt 'Saved OS disk to delete' -InitialValue $SavedDiskName `
            -Rules 'Choose an exact saved OS disk name. This destroys its contents.' `
            -Validate { param($Value) if ($Value -notin $disks.Name) { 'Choose a displayed saved disk name.' } }
        $disk = $disks | Where-Object Name -EQ $SavedDiskName
        Assert-M365DscDevelopmentRecoveryDisk -Disk $disk -Configuration $config -Tags $tags -Location $disk.Location
        $null = Read-M365DscValidatedInput -Prompt 'Saved disk deletion approval' -Rules "Type DELETE $SavedDiskName to permanently remove this recovery disk." `
            -Validate { param($Value) if ($Value -cne "DELETE $SavedDiskName") { 'Enter the exact DELETE confirmation or cancel.' } }
        $null = Remove-AzDisk -ResourceGroupName $config.DiskGroup -DiskName $disk.Name -Force -ErrorAction Stop
        if (-not @(Get-AzResource -ResourceGroupName $config.DiskGroup -ErrorAction Stop).Count)
        {
            $null = Remove-AzResourceGroup -Name $config.DiskGroup -Force -ErrorAction Stop
        }
        Write-Host 'Selected saved recovery disk deleted.'
    }
}
