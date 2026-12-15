[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName,

    [Parameter()]
    [securestring]$BuildAgentPassword
)

$requiredModulesPath = (Resolve-Path -Path $PSScriptRoot\..\..\output\RequiredModules).Path
if ($env:PSModulePath -notlike "*$requiredModulesPath*")
{
    $env:PSModulePath = $env:PSModulePath + ";$requiredModulesPath"
}

Import-Module -Name $PSScriptRoot\AzHelpers.psm1 -Force

$datum = New-DatumStructure -DefinitionFile $PSScriptRoot\..\..\source\Datum.yml
$datum = Get-M365DscProjectConfiguration -Datum $datum
$environments = $datum.Global.Azure.Environments.Keys

if ($BuildAgentPassword)
{
    $passwordPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($BuildAgentPassword)
    try
    {
        $datum.Global.ProjectSettings.BuildAgents.Password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($passwordPointer)
    }
    finally
    {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($passwordPointer)
    }
}
else
{
    $datum = Get-M365DscProjectSecrets -Datum $datum -CredentialType build-agent-password
}

if ($EnvironmentName)
{
    Write-Host "Filtering environments to: $($EnvironmentName -join ', ')" -ForegroundColor Magenta
    $environments = $environments | Where-Object { $EnvironmentName -contains $_ }
}
Update-M365DscEnvironmentMetadata `
    -Datum $datum `
    -ProjectName $datum.Global.ProjectSettings.ProjectName `
    -EnvironmentName $environments | Out-Null
Write-Host "Setting up environments: $($environments -join ', ')" -ForegroundColor Magenta

$vmResourceGroupNames = @{}
foreach ($envName in $environments)
{
    $environment = $datum.Global.Azure.Environments.$envName
    Write-M365DscEnvironmentContext -EnvironmentName $envName -TenantName $environment.AzTenantName `
        -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId `
        -Operation 'Testing connections before VM provisioning'

    $param = @{
        TenantId       = $environment.AzTenantId
        TenantName     = $environment.AzTenantName
        SubscriptionId = $environment.AzSubscriptionId
    }

    # 'HasExchangeOnline' is maintained by the user and controls whether Exchange Online is expected.
    $skipExchangeOnline = $environment.HasExchangeOnline -eq $false
    $param.SkipExchangeOnline = $skipExchangeOnline

    Connect-M365Dsc @param -ErrorAction Stop

    Test-M365DscConnection -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -SkipExchangeOnline:$skipExchangeOnline -ErrorAction Stop
}

foreach ($envName in $environments)
{
    $environment = $datum.Global.Azure.Environments.$envName
    Write-M365DscEnvironmentContext -EnvironmentName $envName -TenantName $environment.AzTenantName `
        -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId `
        -Operation 'Provisioning worker VMs'

    Write-Host "Connecting to environment '$envName'" -ForegroundColor Magenta

    $param = @{
        TenantId       = $environment.AzTenantId
        TenantName     = $environment.AzTenantName
        SubscriptionId = $environment.AzSubscriptionId
    }
    # 'HasExchangeOnline' is maintained by the user and controls whether Exchange Online is expected.
    $param.SkipExchangeOnline = $environment.HasExchangeOnline -eq $false
    Connect-M365Dsc @param -ErrorAction Stop
    Set-AzContext -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -ErrorAction Stop | Out-Null
    Write-Host "Successfully connected to Azure environment '$envName'."

    Initialize-M365DscResourceProvider -SubscriptionId $environment.AzSubscriptionId `
        -ProviderNamespace 'Microsoft.Compute', 'Microsoft.Network', 'Microsoft.ManagedIdentity' -ErrorAction Stop

    $projectName = $datum.Global.ProjectSettings.ProjectName
    $vmName = Get-M365DscAgentVmName -ProjectName $projectName -EnvironmentName $envName
    $identityName = Get-M365DscAgentIdentityName -ProjectName $projectName -EnvironmentName $envName
    $resourceGroupName = Get-M365DscAgentResourceGroupName -ProjectName $projectName -EnvironmentName $envName
    $location = $datum.Global.ProjectSettings.BuildAgents.AzureLocation
    $resourceTags = @{
        Project     = [string]$projectName
        Environment = [string]$envName
        ManagedBy   = 'Bicep'
    }
    $createdVm = $false
    $vm = Get-M365DscAgentVm -ProjectName $projectName -EnvironmentName $envName
    if ($null -ne $vm)
    {
        $resourceGroupName = $vm.ResourceGroupName
        Write-Host "Adopting existing VM '$vmName' in resource group '$resourceGroupName'."
    }
    else
    {
        $bicepCommand = Get-Command -Name bicep -ErrorAction SilentlyContinue
        if (-not $bicepCommand)
        {
            $bicepInstallPath = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Programs\Bicep CLI'
            $bicepExecutablePath = Join-Path -Path $bicepInstallPath -ChildPath 'bicep.exe'
            if (Test-Path -LiteralPath $bicepExecutablePath -PathType Leaf)
            {
                $env:PATH = "$bicepInstallPath;$env:PATH"
                $bicepCommand = Get-Command -Name bicep -ErrorAction SilentlyContinue
            }
        }

        if (-not $bicepCommand)
        {
            $exceptionMessage = "Bicep CLI is required to deploy new VMs. Install it with 'winget install --exact --id Microsoft.Bicep --source winget --accept-source-agreements --accept-package-agreements', then ensure its install directory is on PATH."
            Write-Host $exceptionMessage -ForegroundColor Red
            throw $exceptionMessage
        }

        Write-Host "Creating VM '$vmName' using the Bicep template."
        $resourceGroup = Get-AzResourceGroup -ErrorAction Stop | Where-Object ResourceGroupName -EQ $resourceGroupName
        if (-not $resourceGroup)
        {
            New-AzResourceGroup -Name $resourceGroupName -Location $location -Tag $resourceTags -ErrorAction Stop | Out-Null
        }

        $deployment = Invoke-M365DscResourceGroupDeployment -SubscriptionId $environment.AzSubscriptionId -DeploymentParameters @{
            Name = "build-agent-$envName"
            ResourceGroupName = $resourceGroupName
            TemplateFile = "$PSScriptRoot\..\templates\buildAgent.bicep"
            TemplateParameterObject = @{
                location      = $location
                vmName        = $vmName
                vmSize        = $datum.Global.ProjectSettings.BuildAgents.AzureRoleSize
                adminUsername = $datum.Global.ProjectSettings.BuildAgents.UserName
                adminPassword = $datum.Global.ProjectSettings.BuildAgents.Password
                identityName  = $identityName
                tags          = $resourceTags
            }
            Tag = $resourceTags
        } -ErrorAction Stop

        if ($deployment.ProvisioningState -ne 'Succeeded')
        {
            throw "Bicep deployment for VM '$vmName' did not succeed (state: '$($deployment.ProvisioningState)')."
        }
        $createdVm = $true
    }

    $vmResourceGroupNames[$envName] = $resourceGroupName
    $vmStatus = Get-AzVM -ResourceGroupName $resourceGroupName -Name $vmName -Status -ErrorAction Stop
    $isVmRunning = @($vmStatus.Statuses | Where-Object Code -EQ 'PowerState/running').Count -gt 0
    if (-not $isVmRunning)
    {
        Start-AzVM -ResourceGroupName $resourceGroupName -Name $vmName -ErrorAction Stop | Out-Null
    }

    $vm = Get-AzVM -ResourceGroupName $resourceGroupName -Name $vmName -ErrorAction Stop
    $tagOsDisk = $createdVm
    if (-not $createdVm -and $vm.Tags.ManagedBy -eq 'Bicep' -and
        $vm.Tags.Project -eq $projectName -and $vm.Tags.Environment -eq [string]$envName)
    {
        $resourceGroup = Get-AzResourceGroup -Name $resourceGroupName -ErrorAction Stop
        $tagOsDisk = $resourceGroup.Tags.ManagedBy -eq 'Bicep' -and
            $resourceGroup.Tags.Project -eq $projectName -and
            $resourceGroup.Tags.Environment -eq [string]$envName
    }
    if ($tagOsDisk)
    {
        $osDiskId = [string]$vm.StorageProfile.OsDisk.ManagedDisk.Id
        $expectedOsDiskId = "/subscriptions/$($environment.AzSubscriptionId)/resourceGroups/$resourceGroupName/providers/Microsoft.Compute/disks/$vmName-osdisk"
        if (-not [string]::Equals($osDiskId, $expectedOsDiskId, [StringComparison]::OrdinalIgnoreCase))
        {
            throw "VM '$vmName' does not have the expected Bicep OS disk '$expectedOsDiskId'; no disk ownership tags were changed."
        }
        Update-AzTag -ResourceId $osDiskId -Tag $resourceTags -Operation Merge -ErrorAction Stop | Out-Null
    }
    $snapshotPrefix = $vmName
    if ($snapshotPrefix.Length -gt 55)
    {
        $snapshotPrefix = $snapshotPrefix.Substring(0, 55)
    }
    $diskSnapshots = @(
        @{
            Name    = "$snapshotPrefix-AfterInstall"
            DiskId  = $vm.StorageProfile.OsDisk.ManagedDisk.Id
        }
    ) + @(
        $vm.StorageProfile.DataDisks | ForEach-Object {
            @{
                Name   = "$snapshotPrefix-AfterInstall-Lun$($_.Lun)"
                DiskId = $_.ManagedDisk.Id
            }
        }
    )
    $snapshotLocation = "$($vm.Location)"
    $existingSnapshotNames = @(Get-AzSnapshot -ResourceGroupName $resourceGroupName -ErrorAction Stop | Select-Object -ExpandProperty Name)
    foreach ($diskSnapshot in $diskSnapshots)
    {
        if (-not $diskSnapshot.DiskId)
        {
            throw "VM '$vmName' disk '$($diskSnapshot.Name)' has no managed disk resource ID; it cannot be checkpointed by this script."
        }
        if ($diskSnapshot.Name -in $existingSnapshotNames)
        {
            Write-Host "Disk snapshot '$($diskSnapshot.Name)' already exists."
            continue
        }

        $sourceDiskId = "$($diskSnapshot.DiskId)"
        if ([string]::IsNullOrWhiteSpace($snapshotLocation) -or [string]::IsNullOrWhiteSpace($sourceDiskId))
        {
            throw "VM '$vmName' returned an invalid location or managed disk resource ID."
        }

        $snapshotConfig = New-AzSnapshotConfig `
            -SourceResourceId $sourceDiskId `
            -Location $snapshotLocation `
            -CreateOption Copy `
            -SkuName Standard_LRS `
            -Tag $resourceTags `
            -ErrorAction Stop
        if ($null -eq $snapshotConfig)
        {
            throw "Azure did not create a snapshot configuration for disk '$($diskSnapshot.DiskId)'."
        }

        $snapshot = New-AzSnapshot -ResourceGroupName $resourceGroupName -SnapshotName $diskSnapshot.Name -Snapshot $snapshotConfig -ErrorAction Stop
        if ($null -eq $snapshot)
        {
            throw "Azure did not return the created disk snapshot '$($diskSnapshot.Name)'."
        }
        $existingSnapshotNames += $snapshot.Name
        Write-Host "Created disk snapshot '$($diskSnapshot.Name)'."
    }

}

Write-Host "Finished creating or adopting all VMs for the project '$($datum.Global.ProjectSettings.ProjectName)'" -ForegroundColor Green

# ------------------------------------------------------------------------------------------------------------

Write-Host 'Starting to assign managed identity to VMs and set permissions for Microsoft365DSC workloads' -ForegroundColor Green
foreach ($envName in $environments)
{
    if ($EnvironmentName -and $envName -notin $EnvironmentName)
    {
        Write-Host "Skipping environment '$envName'" -ForegroundColor Yellow
        continue
    }

    $environment = $datum.Global.Azure.Environments."$envName"

    Write-M365DscEnvironmentContext -EnvironmentName $envName -TenantName $environment.AzTenantName `
        -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId `
        -Operation 'Assigning VM managed identities and permissions'

    Write-Host "Connecting to environment '$envName'" -ForegroundColor Magenta
    $param = @{
        TenantId       = $environment.AzTenantId
        TenantName     = $environment.AzTenantName
        SubscriptionId = $environment.AzSubscriptionId
    }
    # 'HasExchangeOnline' is maintained by the user and controls whether Exchange Online is expected.
    $param.SkipExchangeOnline = $environment.HasExchangeOnline -eq $false
    Connect-M365Dsc @param -ErrorAction Stop
    Set-AzContext -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -ErrorAction Stop | Out-Null
    $azureContext = Get-AzContext -ErrorAction Stop
    if ($azureContext.Tenant.Id -ne $environment.AzTenantId -or $azureContext.Subscription.Id -ne $environment.AzSubscriptionId)
    {
        throw "Azure context does not match tenant '$($environment.AzTenantId)' and subscription '$($environment.AzSubscriptionId)' for environment '$envName'. No managed identity changes were made."
    }
    Write-Host "Successfully connected to Azure environment '$envName'."

    $vmName = Get-M365DscAgentVmName -ProjectName $datum.Global.ProjectSettings.ProjectName -EnvironmentName $envName
    $resourceGroupName = $vmResourceGroupNames[$envName]
    if (-not $resourceGroupName)
    {
        throw "No resource group was selected for environment '$envName'."
    }

    $vms = @(Get-AzVM -ResourceGroupName $resourceGroupName -Name $vmName -Status -ErrorAction Stop)
    if ($vms.Count -ne 1)
    {
        throw "Expected one VM named '$vmName' in resource group '$resourceGroupName', found $($vms.Count)."
    }
    $vm = Get-AzVM -ResourceGroupName $resourceGroupName -Name $vmName -ErrorAction Stop
    Write-Host "Working with VM '$vmName' in resource group '$resourceGroupName'."

    $identityName = Get-M365DscAgentIdentityName -ProjectName $datum.Global.ProjectSettings.ProjectName -EnvironmentName $envName
    # Use Az.Resources rather than the AutoRest identity cmdlets, which do not honor DefaultProfile.
    $id = Get-AzResource -ResourceGroupName $resourceGroupName -ResourceType 'Microsoft.ManagedIdentity/userAssignedIdentities' `
        -ErrorAction Stop | Where-Object Name -EQ $identityName
    if (-not $id)
    {
        Write-Host "Managed identity '$identityName' was not found; creating it."
        $id = New-AzResource -ResourceName $identityName -ResourceGroupName $resourceGroupName `
            -ResourceType 'Microsoft.ManagedIdentity/userAssignedIdentities' -ApiVersion '2023-01-31' `
            -Location $vm.Location -PropertyObject @{} -Tag @{
                Project = [string]$datum.Global.ProjectSettings.ProjectName
                Environment = [string]$envName
                ManagedBy = 'Bicep'
            } -Force -ErrorAction Stop
    }
    $identityResourceId = "/subscriptions/$($environment.AzSubscriptionId)/resourceGroups/$resourceGroupName/providers/Microsoft.ManagedIdentity/userAssignedIdentities/$identityName"
    if (-not [string]::Equals([string]$id.ResourceId, $identityResourceId, [StringComparison]::OrdinalIgnoreCase))
    {
        throw "Managed identity '$identityName' did not return the expected resource ID '$identityResourceId'. VM assignment was not attempted."
    }

    $assignedIdentityIds = @($vm.Identity.UserAssignedIdentities.Keys)
    $identityAlreadyAssigned = @(
        $assignedIdentityIds | Where-Object {
            [string]::Equals([string]$_, $identityResourceId, [StringComparison]::OrdinalIgnoreCase)
        }
    ).Count -gt 0
    if (-not $identityAlreadyAssigned)
    {
        Write-Host "Assigning managed identity '$identityName' to VM '$vmName'."
        $identityIds = $assignedIdentityIds + $identityResourceId
        $identityType = 'UserAssigned'
        if ($vm.Identity.Type -match 'SystemAssigned')
        {
            $identityType = 'SystemAssignedUserAssigned'
        }
        Update-AzVM -ResourceGroupName $resourceGroupName -VM $vm -IdentityType $identityType -IdentityId $identityIds -ErrorAction Stop | Out-Null
    }
    else
    {
        Write-Host "Managed identity '$identityName' is already assigned to VM '$vmName'."
    }

    # The build agent identity is an Azure user-assigned managed identity, so it has a service principal but no application registration.
    $azIdentity = New-M365DscIdentity -Name $identityName -OnlyServicePrincipals -PassThru
    Write-Host "Setting permissions for managed identity '$identityName' in environment '$envName'."
    Write-Host "[Progress] Setting Graph and directory permissions for '$identityName' in '$envName'. Permission compilation, role assignment and the VM run command can take several minutes."
    Add-M365DscIdentityPermission -Identity $azIdentity -AccessType Update

    Write-Host "[Progress] Setting WSMan MaxEnvelopeSizekb on '$vmName' with an Azure Run Command."
    # A run command from an interrupted earlier attempt may still be executing; Azure answers 409 until it finishes.
    $runCommand = $null
    $runCommandDeadline = [DateTime]::UtcNow.AddMinutes(10)
    while ($true)
    {
        try
        {
            $runCommand = Invoke-AzVMRunCommand `
                -ResourceGroupName $resourceGroupName `
                -VMName $vmName `
                -CommandId 'RunPowerShellScript' `
                -ScriptString "Set-Item -Path WSMan:\localhost\MaxEnvelopeSizekb -Value 8192" `
                -ErrorAction Stop
            break
        }
        catch
        {
            $isBusy = $_.Exception.Message -match 'Run command extension execution is in progress|Conflict'
            if (-not $isBusy -or [DateTime]::UtcNow -ge $runCommandDeadline)
            {
                throw
            }
            Write-Host "[Progress] A previous run command is still executing on '$vmName'; waiting 30 seconds before retrying (up to 10 minutes)."
            Start-Sleep -Seconds 30
        }
    }
    if ($runCommand.Status -ne 'Succeeded')
    {
        $runCommandOutput = ($runCommand.Value | ForEach-Object Message) -join [Environment]::NewLine
        throw "Azure Run Command failed to set WSMan MaxEnvelopeSizekb on '$vmName' (status: $($runCommand.Status)). $runCommandOutput"
    }
}

Write-Host 'Finished assigning managed identity to VMs and setting permissions for Microsoft365DSC workloads' -ForegroundColor Green

Write-Host 'All done.'
