[CmdletBinding()]
param (
    [Parameter()]
    [string[]]$EnvironmentName
)

$defaultModulePaths = @(
    if ($PSVersionTable.PSEdition -eq 'Core')
    {
        Join-Path -Path ([Environment]::GetFolderPath('MyDocuments')) -ChildPath 'PowerShell\Modules'
        Join-Path -Path $env:ProgramFiles -ChildPath 'PowerShell\Modules'
    }
    else
    {
        Join-Path -Path ([Environment]::GetFolderPath('MyDocuments')) -ChildPath 'WindowsPowerShell\Modules'
    }
    Join-Path -Path $PSHOME -ChildPath 'Modules'
    Join-Path -Path $env:ProgramFiles -ChildPath 'WindowsPowerShell\Modules'
    Join-Path -Path $env:windir -ChildPath 'System32\WindowsPowerShell\v1.0\Modules'
)
$currentModulePaths = $env:PSModulePath -split [System.IO.Path]::PathSeparator | Where-Object { $_ }
$env:PSModulePath = (@($defaultModulePaths) + $currentModulePaths | Select-Object -Unique) -join [System.IO.Path]::PathSeparator

$requiredModulesPath = (Resolve-Path -Path $PSScriptRoot\..\..\output\RequiredModules).Path
$requiredModuleVersions = Import-PowerShellDataFile -Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..\RequiredModules.psd1')
$existingModulePaths = $env:PSModulePath -split [System.IO.Path]::PathSeparator |
    Where-Object { $_ -and $_ -ne $requiredModulesPath }
$env:PSModulePath = (@($requiredModulesPath) + $existingModulePaths) -join [System.IO.Path]::PathSeparator

$loadedAzureAndGraphModules = @(
    Get-Module |
        Where-Object { $_.Name -like 'Az.*' -or $_.Name -like 'Microsoft.Graph.*' }
)
if ($loadedAzureAndGraphModules.Count -gt 0)
{
    $loadedModuleNames = $loadedAzureAndGraphModules | ForEach-Object { "$($_.Name) $($_.Version)" }
    throw "This script requires a fresh PowerShell session. Close and reopen PowerShell, then rerun it. Already-loaded Azure or Graph modules: $($loadedModuleNames -join ', ')."
}

try
{
    Import-Module -Name Az.Accounts -RequiredVersion $requiredModuleVersions['Az.Accounts'] -ErrorAction Stop
    Import-Module -Name Az.Compute -RequiredVersion $requiredModuleVersions['Az.Compute'] -ErrorAction Stop
    Import-Module -Name Az.Resources -RequiredVersion $requiredModuleVersions['Az.Resources'] -ErrorAction Stop
    Import-Module -Name Microsoft.Graph.Applications -RequiredVersion $requiredModuleVersions['Microsoft.Graph.Applications'] -ErrorAction Stop
    Import-Module -Name Microsoft.Graph.Identity.DirectoryManagement -RequiredVersion $requiredModuleVersions['Microsoft.Graph.Identity.DirectoryManagement'] -ErrorAction Stop
    Import-Module -Name Microsoft.Graph.Identity.Governance -RequiredVersion $requiredModuleVersions['Microsoft.Graph.Identity.Governance'] -ErrorAction Stop
}
catch
{
    throw "Failed to load the pinned Azure or Microsoft Graph PowerShell modules. If an Azure or Graph assembly is already loaded, close and reopen the PowerShell terminal before rerunning. $($_.Exception.Message)"
}

Import-Module -Name Microsoft.Graph.Identity.Governance -RequiredVersion '2.41.1' -ErrorAction Stop
Import-Module -Name $PSScriptRoot\AzHelpers.psm1 -Force
. "$PSScriptRoot\..\InteractiveInput.ps1"
$datum = New-DatumStructure -DefinitionFile $PSScriptRoot\..\..\source\Datum.yml
$selectedEnvironmentNames = @($datum.Global.Azure.Environments.Keys | Where-Object {
        -not $EnvironmentName -or $_ -in $EnvironmentName
    })
Update-M365DscEnvironmentMetadata `
    -Datum $datum `
    -ProjectName $datum.Global.ProjectSettings.ProjectName `
    -EnvironmentName $selectedEnvironmentNames | Out-Null
$datum = Get-M365DscProjectSecrets -Datum $datum -CredentialType personal-access-token

function Remove-M365DscAgentPoolAgents
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$OrganizationName,

        [Parameter(Mandatory)]
        [string]$AgentPoolName,

        [Parameter(Mandatory)]
        [string]$PersonalAccessToken,

        [Parameter(Mandatory)]
        [string]$ProjectName,

        [Parameter(Mandatory)]
        [string]$EnvironmentName
    )

    $vmName = Get-M365DscAgentVmName -ProjectName $ProjectName -EnvironmentName $EnvironmentName
    # Match the Bicep template's 15-character Windows computer-name limit.
    $computerName = $vmName.Substring(0, [Math]::Min($vmName.Length, 15))
    $agentNamePattern = '^{0}-\d+$' -f [regex]::Escape($computerName)
    $encodedOrganizationName = [Uri]::EscapeDataString($OrganizationName)
    $encodedPoolName = [Uri]::EscapeDataString($AgentPoolName)
    $authorization = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$PersonalAccessToken"))
    $headers = @{ Authorization = "Basic $authorization" }
    $apiBaseUri = "https://dev.azure.com/$encodedOrganizationName/_apis/distributedtask"
    $poolUri = "$apiBaseUri/pools?poolName=$encodedPoolName&api-version=7.1"
    function Invoke-AgentCleanupRequest
    {
        param([string]$Uri, [string]$Method)
        try
        {
            Invoke-RestMethod -Uri $Uri -Headers $headers -Method $Method -ErrorAction Stop
        }
        catch
        {
            $statusCode = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode }
                elseif ($_.Exception.StatusCode) { [int]$_.Exception.StatusCode } else { 0 }
            if ($statusCode -in 401, 403, 404)
            {
                throw "Azure DevOps agent cleanup returned HTTP $statusCode for $Method '$Uri' (environment '$EnvironmentName'). Verify OrganizationName, AgentPoolName, and the KDBX PAT's organization access, expiry, and Agent Pools (Read & manage) permission. Azure device-code sign-in does not authenticate this request. A 404 is not proof that the pool or agent is absent."
            }
            throw
        }
    }
    $pools = @((Invoke-AgentCleanupRequest -Uri $poolUri -Method Get).value |
        Where-Object name -EQ $AgentPoolName)

    if ($pools.Count -eq 0)
    {
        Write-Warning "Azure DevOps agent pool '$AgentPoolName' was not found; no agent records were removed."
        return
    }
    if ($pools.Count -ne 1)
    {
        throw "Expected one Azure DevOps agent pool named '$AgentPoolName', found $($pools.Count)."
    }

    $agentsUri = "$apiBaseUri/pools/$($pools[0].id)/agents?api-version=7.1"
    $agents = @((Invoke-AgentCleanupRequest -Uri $agentsUri -Method Get).value |
        Where-Object { $_.name -match $agentNamePattern })

    if ($agents.Count -eq 0)
    {
        Write-Host "No Azure DevOps agent records were found for environment '$EnvironmentName'."
        return
    }

    foreach ($agent in $agents)
    {
        if ($agent.status -eq 'online')
        {
            Write-Warning "Azure DevOps agent '$($agent.name)' is still online and was not removed."
            continue
        }

        $agentUri = "$apiBaseUri/pools/$($pools[0].id)/agents/$($agent.id)?api-version=7.1"
        Invoke-AgentCleanupRequest -Uri $agentUri -Method Delete | Out-Null
        Write-Host "Removed offline Azure DevOps agent '$($agent.name)' from pool '$AgentPoolName'."
    }
}

function Invoke-M365DscWorkerAgentCleanup
{
    param(
        [Parameter(Mandatory)][hashtable]$Parameters,
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$Failures
    )
    try { Remove-M365DscAgentPoolAgents @Parameters }
    catch
    {
        if (Test-M365DscInputCancellation -ErrorRecord $_) { throw }
        $message = "Azure DevOps agent cleanup remains incomplete for '$($Parameters.EnvironmentName)': $($_.Exception.Message)"
        $Failures.Add($message)
        Write-Warning "$message Continuing Azure resource cleanup for other selected environments. Earlier removals are not rolled back."
    }
}

function Remove-M365DscWorkerSupportResources
{
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$EnvironmentName,
        [Parameter(Mandatory)][string]$VmName,
        [Parameter(Mandatory)][string]$IdentityName,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resources
    )

    $snapshotPrefix = $VmName.Substring(0, [Math]::Min($VmName.Length, 55))
    $targets = foreach ($resource in $Resources)
    {
        $type = [string]$resource.ResourceType
        $name = [string]$resource.Name
        $order = if ($type -ieq 'Microsoft.Compute/snapshots' -and $name -like "$snapshotPrefix-AfterInstall*") { 10 }
            elseif ($type -ieq 'Microsoft.Compute/disks' -and $name -ieq "$VmName-osdisk") { 20 }
            elseif ($type -ieq 'Microsoft.Network/networkInterfaces' -and $name -ieq "$VmName-nic") { 30 }
            elseif ($type -ieq 'Microsoft.Network/virtualNetworks' -and $name -ieq "$VmName-vnet") { 40 }
            elseif ($type -ieq 'Microsoft.Network/natGateways' -and $name -ieq "$VmName-nat") { 50 }
            elseif ($type -ieq 'Microsoft.Network/networkSecurityGroups' -and $name -ieq "$VmName-nsg") { 60 }
            elseif ($type -ieq 'Microsoft.Network/publicIPAddresses' -and $name -ieq "$VmName-nat-pip") { 70 }
            elseif ($type -ieq 'Microsoft.ManagedIdentity/userAssignedIdentities' -and $name -ieq $IdentityName) { 80 }
            else { continue }
        [pscustomobject]@{ Resource = $resource; Order = $order }
    }

    $retainNetworkDependencies = $false
    $retainVirtualNetwork = $false
    $retainNatPublicIp = $false
    foreach ($target in @($targets | Sort-Object Order))
    {
        $resource = $target.Resource
        $isVnet = $resource.ResourceType -ieq 'Microsoft.Network/virtualNetworks'
        $isNic = $resource.ResourceType -ieq 'Microsoft.Network/networkInterfaces'
        $isNat = $resource.ResourceType -ieq 'Microsoft.Network/natGateways'
        if ($isVnet -and $retainVirtualNetwork)
        {
            Write-Warning "Leaving '$($resource.ResourceId)' because the worker network interface was retained."
            continue
        }
        if ($retainNetworkDependencies -and $resource.ResourceType -in 'Microsoft.Network/natGateways', 'Microsoft.Network/networkSecurityGroups', 'Microsoft.Network/publicIPAddresses')
        {
            Write-Warning "Leaving '$($resource.ResourceId)' because the worker virtual network was retained."
            continue
        }
        if ($retainNatPublicIp -and $resource.ResourceType -ieq 'Microsoft.Network/publicIPAddresses')
        {
            Write-Warning "Leaving '$($resource.ResourceId)' because the worker NAT gateway was retained."
            continue
        }
        $expectedId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/$($resource.ResourceType)/$($resource.Name)"
        if ([string]$resource.ResourceId -ine $expectedId)
        {
            throw "Unexpected resource ID for '$($resource.Name)' in '$ResourceGroupName'; cleanup stopped before deleting it."
        }
        $tags = $resource.Tags
        $owned = $tags.ManagedBy -eq 'Bicep' -and $tags.Project -eq $ProjectName -and $tags.Environment -eq $EnvironmentName
        if (-not $owned)
        {
            if (($tags.ManagedBy -and $tags.ManagedBy -ne 'Bicep') -or
                ($tags.Project -and $tags.Project -ne $ProjectName) -or
                ($tags.Environment -and $tags.Environment -ne $EnvironmentName))
            {
                Write-Warning "Leaving '$($resource.ResourceId)': its ownership tags belong to another project, environment, or manager."
                if ($isVnet) { $retainNetworkDependencies = $true }
                if ($isNic) { $retainVirtualNetwork = $true; $retainNetworkDependencies = $true }
                if ($isNat) { $retainNatPublicIp = $true }
                continue
            }
        }
        if ($isVnet)
        {
            $vnet = Get-AzResource -ResourceId $resource.ResourceId -ExpandProperties -ErrorAction Stop
            if (-not $vnet -or -not $vnet.Properties -or $null -eq $vnet.Properties.subnets)
            {
                throw "Could not inspect subnets of '$($resource.ResourceId)'; cleanup stopped before deleting the network."
            }
            $unsafeSubnets = @($vnet.Properties.subnets | Where-Object {
                    $_.Name -ne 'default' -or
                    @($_.Properties.ipConfigurations).Where({ $null -ne $_ }).Count -gt 0 -or
                    @($_.Properties.privateEndpoints).Where({ $null -ne $_ }).Count -gt 0 -or
                    @($_.Properties.resourceNavigationLinks).Where({ $null -ne $_ }).Count -gt 0 -or
                    @($_.Properties.serviceAssociationLinks).Where({ $null -ne $_ }).Count -gt 0 -or
                    @($_.Properties.delegations).Where({ $null -ne $_ }).Count -gt 0
                })
            if ($unsafeSubnets.Count -or @($vnet.Properties.virtualNetworkPeerings).Where({ $null -ne $_ }).Count)
            {
                Write-Warning "Leaving '$($resource.ResourceId)': it contains non-default or attached subnets, or network peerings."
                $retainNetworkDependencies = $true
                continue
            }
        }
        if (-not $owned -or $isVnet)
        {
            if (-not $owned)
            {
                Write-Warning "Unverified name match: '$($resource.ResourceId)'. Its tags do not establish ownership. Deleting it could affect other resources."
            }
            else
            {
                Write-Warning "Review '$($resource.ResourceId)' before deleting it: network resources may be shared even when tagged."
            }
            $phrase = "DELETE $($resource.Name)"
            $answer = Read-M365DscValidatedInput -Prompt 'Delete reviewed resource' `
                -Rules "Type $phrase to delete this resource; Enter skips it." -AllowEmpty -Validate {
                    param($Value)
                    if ($Value -and $Value -cne $phrase) { "Type $phrase exactly, or press Enter to skip." }
                }
            if (-not $answer)
            {
                Write-Warning "Skipped resource '$($resource.ResourceId)'."
                if ($isVnet) { $retainNetworkDependencies = $true }
                if ($isNic) { $retainVirtualNetwork = $true; $retainNetworkDependencies = $true }
                if ($isNat) { $retainNatPublicIp = $true }
                continue
            }
        }
        try
        {
            Remove-AzResource -ResourceId $resource.ResourceId -Force -ErrorAction Stop | Out-Null
        }
        catch
        {
            throw "Failed to remove '$($resource.ResourceId)'. Earlier removals were not rolled back. $($_.Exception.Message)"
        }
        Write-Host "Removed worker resource '$($resource.ResourceId)'."
    }
}

$agentCleanupFailures = [Collections.Generic.List[string]]::new()
foreach ($envName in $datum.Global.Azure.Environments.Keys)
{
    $environment = $datum.Global.Azure.Environments.$envName

    if ($EnvironmentName -and $envName -notin $EnvironmentName)
    {
        Write-Host "Skipping environment '$envName'." -ForegroundColor Yellow
        continue
    }

    Write-M365DscEnvironmentContext -EnvironmentName $envName -TenantName $environment.AzTenantName `
        -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId `
        -Operation 'Removing worker identities and VMs'

    $param = @{
        TenantId       = $environment.AzTenantId
        TenantName     = $environment.AzTenantName
        SubscriptionId = $environment.AzSubscriptionId
    }

    # 'HasExchangeOnline' is maintained by the user and controls whether Exchange Online is expected.
    $skipExchangeOnline = $environment.HasExchangeOnline -eq $false
    $param.SkipExchangeOnline = $skipExchangeOnline

    Connect-M365Dsc @param -ErrorAction Stop

    if (-not (Test-M365DscConnection -TenantId $environment.AzTenantId -SubscriptionId $environment.AzSubscriptionId -SkipExchangeOnline:$skipExchangeOnline -ErrorAction Stop))
    {
        throw "Tenant or subscription connection mismatch for '$envName'; no worker resources were removed."
    }

    $identityName = Get-M365DscAgentIdentityName -ProjectName $datum.Global.ProjectSettings.ProjectName -EnvironmentName $envName
    $agentPoolCleanupParameters = @{
        OrganizationName    = [string]$datum.Global.ProjectSettings.OrganizationName
        AgentPoolName       = [string]$datum.Global.ProjectSettings.AgentPoolName
        PersonalAccessToken = [string]$datum.Global.ProjectSettings.PersonalAccessToken
        ProjectName         = [string]$datum.Global.ProjectSettings.ProjectName
        EnvironmentName     = [string]$envName
    }
    $identity = Get-M365DscIdentity -Name $identityName
    if ($null -ne $identity)
    {
        Remove-M365DscIdentityPermission -Identity $identity -SkipGraphApiPermissions
        Remove-M365DscIdentity -Name $identity.DisplayName
        Write-Host "Successfully removed identity '$($identity.DisplayName)' for environment '$envName'."
    }
    else
    {
        Write-Host "Identity '$identityName' does not exist."
    }

    $environment = $datum.Global.Azure.Environments.$envName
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
    if (-not $azureContext -or $azureContext.Tenant.Id -ne $environment.AzTenantId -or
        $azureContext.Subscription.Id -ne $environment.AzSubscriptionId)
    {
        throw "Azure context does not match the selected tenant and subscription for '$envName'; worker resource cleanup stopped."
    }
    Write-Host "Successfully connected to Azure environment '$envName'."

    $projectName = $datum.Global.ProjectSettings.ProjectName
    $vmName = Get-M365DscAgentVmName -ProjectName $projectName -EnvironmentName $envName
    $vm = Get-M365DscAgentVm -ProjectName $projectName -EnvironmentName $envName
    if ($null -eq $vm)
    {
        $resourceGroupName = Get-M365DscAgentResourceGroupName -ProjectName $projectName -EnvironmentName $envName
        $resourceGroup = @(Get-AzResourceGroup -ErrorAction Stop | Where-Object ResourceGroupName -EQ $resourceGroupName)
        if ($resourceGroup.Count -eq 0)
        {
            Write-Host "VM '$vmName' and expected resource group '$resourceGroupName' were not found."
            Invoke-M365DscWorkerAgentCleanup -Parameters $agentPoolCleanupParameters -Failures $agentCleanupFailures
            continue
        }
        if ($resourceGroup.Count -ne 1) { throw "Resource group '$resourceGroupName' was not uniquely identified." }
        $resourceGroup = $resourceGroup[0]
        Write-Host "VM '$vmName' was not found; checking remaining resources in '$resourceGroupName'."
    }
    else
    {
        $resourceGroupName = $vm.ResourceGroupName
        $resourceGroup = Get-AzResourceGroup -Name $resourceGroupName -ErrorAction Stop
    }

    $isBicepResourceGroup = $resourceGroup.Tags.ManagedBy -eq 'Bicep' `
        -and $resourceGroup.Tags.Project -eq $projectName `
        -and $resourceGroup.Tags.Environment -eq [string]$envName
    $isAutomatedLabResourceGroup = (
        $resourceGroup.Tags.ManagedBy -eq 'AutomatedLab' `
            -and $resourceGroup.Tags.Project -eq $projectName `
            -and $resourceGroup.Tags.Environment -eq [string]$envName
    ) -or $resourceGroup.Tags.AutomatedLab -eq "$projectName$envName"

    if ($isAutomatedLabResourceGroup -and $null -ne $vm)
    {
        Write-Host "Removing AutomatedLab-managed resource group '$resourceGroupName' for environment '$envName'."
        Remove-AzResourceGroup -Name $resourceGroupName -Force -ErrorAction Stop | Out-Null
        Write-Host "Removed resource group '$resourceGroupName'."
        Invoke-M365DscWorkerAgentCleanup -Parameters $agentPoolCleanupParameters -Failures $agentCleanupFailures
        continue
    }

    if ($isBicepResourceGroup)
    {
        $groupResources = @(Get-AzResource -ResourceGroupName $resourceGroupName -ErrorAction Stop)
        $unmanagedResources = @($groupResources | Where-Object {
            $_.Tags.ManagedBy -ne 'Bicep' `
                -or $_.Tags.Project -ne $datum.Global.ProjectSettings.ProjectName `
                -or $_.Tags.Environment -ne [string]$envName
        })
        if ($unmanagedResources.Count -eq 0)
        {
            Write-Host "Removing Bicep-managed resource group '$resourceGroupName' for environment '$envName'."
            Remove-AzResourceGroup -Name $resourceGroupName -Force -ErrorAction Stop | Out-Null
            Write-Host "Removed resource group '$resourceGroupName'."
            Invoke-M365DscWorkerAgentCleanup -Parameters $agentPoolCleanupParameters -Failures $agentCleanupFailures
            continue
        }

        Write-Warning "Resource group '$resourceGroupName' contains resources without matching Bicep ownership tags. Unrelated resources will be retained."
    }
    elseif ($null -eq $vm)
    {
        Write-Warning "Resource group '$resourceGroupName' does not have matching Bicep ownership tags; it and its resources were left untouched."
        Invoke-M365DscWorkerAgentCleanup -Parameters $agentPoolCleanupParameters -Failures $agentCleanupFailures
        continue
    }

    if ($null -ne $vm)
    {
        $diskIds = @(
            $vm.StorageProfile.OsDisk.ManagedDisk.Id
            $vm.StorageProfile.DataDisks | ForEach-Object { $_.ManagedDisk.Id }
        ) | Where-Object { $_ }
        $networkInterfaceIds = @($vm.NetworkProfile.NetworkInterfaces | ForEach-Object Id)
        $publicIpIds = @(
            foreach ($networkInterfaceId in $networkInterfaceIds)
            {
                $networkInterface = Get-AzResource -ResourceId $networkInterfaceId -ExpandProperties -ErrorAction Stop
                $networkInterface.Properties.ipConfigurations |
                    ForEach-Object { $_.properties.publicIPAddress.id }
            }
        ) | Where-Object { $_ }
        $snapshotPrefix = $vmName
        if ($snapshotPrefix.Length -gt 55)
        {
            $snapshotPrefix = $snapshotPrefix.Substring(0, 55)
        }
        Remove-AzVM -ResourceGroupName $vm.ResourceGroupName -Name $vmName -Force -ErrorAction Stop | Out-Null

        foreach ($diskId in $diskIds)
        {
            $diskIdParts = $diskId -split '/'
            $diskResourceGroupName = $diskIdParts[4]
            $diskName = $diskIdParts[-1]
            Remove-AzDisk -ResourceGroupName $diskResourceGroupName -DiskName $diskName -Force -ErrorAction Stop | Out-Null
        }
        foreach ($networkInterfaceId in $networkInterfaceIds)
        {
            Remove-AzResource -ResourceId $networkInterfaceId -Force -ErrorAction Stop | Out-Null
        }
        foreach ($publicIpId in $publicIpIds)
        {
            $publicIp = Get-AzResource -ResourceId $publicIpId -ExpandProperties -ErrorAction Stop
            if (-not $publicIp.Properties.ipConfiguration)
            {
                Remove-AzResource -ResourceId $publicIpId -Force -ErrorAction Stop | Out-Null
            }
            else
            {
                Write-Warning "Public IP '$publicIpId' is still associated with a network interface and was left in place."
            }
        }
        $snapshots = Get-AzSnapshot -ResourceGroupName $vm.ResourceGroupName -ErrorAction Stop |
            Where-Object Name -Like "$snapshotPrefix-AfterInstall*"
        foreach ($snapshot in $snapshots)
        {
            Remove-AzSnapshot -ResourceGroupName $vm.ResourceGroupName -SnapshotName $snapshot.Name -Force -ErrorAction Stop | Out-Null
        }
        Write-Host "Removed VM '$vmName' and its attached disks and network interfaces."
    }
    if ($isBicepResourceGroup)
    {
        $remainingResources = @(Get-AzResource -ResourceGroupName $resourceGroupName -ErrorAction Stop)
        Remove-M365DscWorkerSupportResources -ResourceGroupName $resourceGroupName -SubscriptionId $environment.AzSubscriptionId `
            -ProjectName $projectName -EnvironmentName $envName -VmName $vmName -IdentityName $identityName -Resources $remainingResources
        $remainingResources = @(Get-AzResource -ResourceGroupName $resourceGroupName -ErrorAction Stop)
        if ($remainingResources.Count -eq 0)
        {
            Write-Host "Removing empty Bicep-managed resource group '$resourceGroupName'."
            Remove-AzResourceGroup -Name $resourceGroupName -Force -ErrorAction Stop | Out-Null
            Write-Host "Removed resource group '$resourceGroupName'."
        }
        else
        {
            $remainingNames = @($remainingResources | ForEach-Object { "$($_.ResourceType)/$($_.Name)" }) -join ', '
            Write-Warning "Resource group '$resourceGroupName' remains because it contains: $remainingNames"
        }
    }
    Invoke-M365DscWorkerAgentCleanup -Parameters $agentPoolCleanupParameters -Failures $agentCleanupFailures
}

if ($agentCleanupFailures.Count)
{
    Write-Warning "Worker cleanup is incomplete. Azure resource cleanup was attempted for all selected environments, but Azure DevOps agent records remain unverified. These failures are nonfatal; review and retry agent cleanup separately:`n$($agentCleanupFailures -join "`n")"
    return
}
Write-Host 'Finished worker cleanup.'
