BeforeAll {
    $cleanupPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Azure\96 Remove Workers.ps1'
    $tokens = $null
    $parseErrors = $null
    $cleanupAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $cleanupPath,
        [ref]$tokens,
        [ref]$parseErrors
    )
    $parseErrors | Should -BeNullOrEmpty

    $cleanupFunction = $cleanupAst.Find({
            param($astNode)
            $astNode -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $astNode.Name -eq 'Remove-M365DscAgentPoolAgents'
        }, $true)
    . ([scriptblock]::Create($cleanupFunction.Extent.Text))
    $agentCleanupFunction = $cleanupAst.Find({
            param($astNode)
            $astNode -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $astNode.Name -eq 'Invoke-M365DscWorkerAgentCleanup'
        }, $true)
    . ([scriptblock]::Create($agentCleanupFunction.Extent.Text))
    $supportFunction = $cleanupAst.Find({
            param($astNode)
            $astNode -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $astNode.Name -eq 'Remove-M365DscWorkerSupportResources'
        }, $true)
    . ([scriptblock]::Create($supportFunction.Extent.Text))
    . "$PSScriptRoot\..\..\lab\InteractiveInput.ps1"

    function Get-M365DscAgentVmName
    {
        param (
            [string]$ProjectName,
            [string]$EnvironmentName
        )

        return "Lcm$ProjectName$EnvironmentName"
    }
    function Get-M365DscAgentResourceGroupName
    {
        param ([string]$ProjectName, [string]$EnvironmentName)
        return "$ProjectName-$EnvironmentName-rg"
    }
}

Describe 'Azure DevOps worker agent cleanup' {
    BeforeEach {
        $script:deletedAgentUris = @()
        Mock Write-Host {}
        Mock Invoke-RestMethod {
            if ($Method -eq 'Get' -and $Uri -match '/pools\?')
            {
                return @{ value = @(@{ id = 14; name = 'DSC-AzurePool' }) }
            }

            if ($Method -eq 'Get')
            {
                return @{
                    value = @(
                        @{ id = 21; name = 'LcmDSC-AzureDev-1'; status = 'offline' }
                        @{ id = 22; name = 'LcmDSC-AzureDev-2'; status = 'online' }
                        @{ id = 23; name = 'LcmDSC-AzureTest-1'; status = 'offline' }
                        @{ id = 24; name = 'UnrelatedAgent-1'; status = 'offline' }
                        @{ id = 25; name = 'LcmDSC-AzureDev-3'; status = 'offline' }
                    )
                }
            }

            $script:deletedAgentUris += $Uri
        }
    }

    It 'Removes only offline agents belonging to the selected environment' {
        Remove-M365DscAgentPoolAgents `
            -OrganizationName 'workshop-org' `
            -AgentPoolName 'DSC-AzurePool' `
            -PersonalAccessToken 'test-token' `
            -ProjectName 'DSC-Azure' `
            -EnvironmentName 'Dev'

        $script:deletedAgentUris | Should -HaveCount 2
        $script:deletedAgentUris[0] | Should -Match '/pools/14/agents/21\?api-version=7\.1$'
        $script:deletedAgentUris[1] | Should -Match '/pools/14/agents/25\?api-version=7\.1$'
    }

    It 'reports HTTP <Status> at the <Stage> endpoint without dumping HTML or exposing the PAT' -ForEach @(
        @{ Status = 404; Stage = 'pool' }
        @{ Status = 404; Stage = 'agents' }
        @{ Status = 404; Stage = 'delete' }
        @{ Status = 401; Stage = 'pool' }
        @{ Status = 403; Stage = 'pool' }
    ) {
        Mock Invoke-RestMethod {
            if ($Uri -match '/pools\?' -and $Stage -ne 'pool') {
                return @{ value = @(@{ id = 14; name = 'DSC-AzurePool' }) }
            }
            if ($Method -eq 'Get' -and $Stage -eq 'delete') {
                return @{ value = @(@{ id = 21; name = 'LcmDSCDev-1'; status = 'offline' }) }
            }
            throw [Net.Http.HttpRequestException]::new('<html>error</html>', $null, [Net.HttpStatusCode]$Status)
        }
        $caught = $null
        try {
            Remove-M365DscAgentPoolAgents -OrganizationName 'workshop-org' -AgentPoolName 'DSC-AzurePool' `
                -PersonalAccessToken 'sensitive-test-token' -ProjectName DSC -EnvironmentName Dev
        }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception.Message | Should -Match "HTTP $Status"
        $caught.Exception.Message | Should -Match 'https://dev.azure.com/workshop-org/'
        $caught.Exception.Message | Should -Match 'Azure device-code sign-in does not authenticate'
        $caught.Exception.Message | Should -Not -Match '<html>|sensitive-test-token'
        Should -Invoke Write-Host -Times 0 -ParameterFilter { $Object -like 'Removed offline Azure DevOps agent*' }
    }

    It 'does not treat unrelated failures as missing agents' {
        Mock Invoke-RestMethod { throw 'Synthetic network error' }
        { Remove-M365DscAgentPoolAgents -OrganizationName org -AgentPoolName pool `
            -PersonalAccessToken token -ProjectName DSC -EnvironmentName Dev } | Should -Throw '*Synthetic network error*'
    }
}

Describe 'Bicep worker resource group cleanup' {
    BeforeAll {
        $loop = $cleanupAst.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.ForEachStatementAst] -and
            $_.Extent.Text -like '*Removing worker identities and VMs*'
        }
        $failureCheck = $cleanupAst.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.IfStatementAst] -and
            $_.Extent.Text -like '*Worker cleanup is incomplete*'
        }
        $cleanup = [scriptblock]::Create($loop.Extent.Text + "`n" + $failureCheck.Extent.Text + "`n" + $cleanupAst.EndBlock.Statements[-1].Extent.Text)
        function Write-M365DscEnvironmentContext { param($EnvironmentName, $TenantName, $TenantId, $SubscriptionId, $Operation) }
        function Connect-M365Dsc { [CmdletBinding()]param($TenantId, $TenantName, $SubscriptionId, $SkipExchangeOnline) }
        function Test-M365DscConnection { [CmdletBinding()]param($TenantId, $SubscriptionId, $SkipExchangeOnline) }
        function Set-AzContext { [CmdletBinding()]param($TenantId, $SubscriptionId) }
        function Get-AzContext { [CmdletBinding()]param() }
        function Get-M365DscAgentIdentityName { param($ProjectName, $EnvironmentName) 'identity' }
        function Get-M365DscIdentity { param($Name) }
        function Get-M365DscAgentVm { param($ProjectName, $EnvironmentName) }
        function Get-AzResourceGroup { [CmdletBinding()]param($Name) }
        function Get-AzResource { [CmdletBinding()]param($ResourceGroupName, $ResourceId, [switch]$ExpandProperties) }
        function Remove-AzResourceGroup { [CmdletBinding()]param($Name, [switch]$Force) }
        function Remove-AzVM { [CmdletBinding()]param($ResourceGroupName, $Name, [switch]$Force) }
        function Remove-AzDisk { [CmdletBinding()]param($ResourceGroupName, $DiskName, [switch]$Force) }
        function Get-AzSnapshot { [CmdletBinding()]param($ResourceGroupName) }
        function Remove-AzResource { [CmdletBinding()]param($ResourceId, [switch]$Force) }
    }
    BeforeEach {
        $EnvironmentName = @('Dev')
        $agentCleanupFailures = [Collections.Generic.List[string]]::new()
        $datum = @{ Global = @{
            ProjectSettings = @{ ProjectName = 'DSC'; OrganizationName = 'org'; AgentPoolName = 'pool'; PersonalAccessToken = 'test' }
            Azure = @{ Environments = @{ Dev = @{
                AzTenantName = 'dev.example'; AzTenantId = 'tenant'; AzSubscriptionId = 'subscription'; HasExchangeOnline = $false
            } } }
        } }
        $tags = @{ Project = 'DSC'; Environment = 'Dev'; ManagedBy = 'Bicep' }
        $resources = @(
            @{ Name = 'worker'; Tags = $tags },
            @{ Name = 'worker-osdisk'; Tags = $tags },
            @{ Name = 'identity'; Tags = $tags },
            @{ Name = 'network'; Tags = $tags },
            @{ Name = 'snapshot'; Tags = $tags }
        )
        Mock Write-Host {}
        Mock Write-Warning {}
        Mock Write-M365DscEnvironmentContext {}
        Mock Connect-M365Dsc {}
        Mock Test-M365DscConnection { $true }
        Mock Set-AzContext {}
        Mock Get-AzContext { @{ Tenant = @{ Id = 'tenant' }; Subscription = @{ Id = 'subscription' } } }
        Mock Get-M365DscIdentity { $null }
        Mock Get-M365DscAgentVm {
            @{
                ResourceGroupName = 'DSC-Dev-rg'
                StorageProfile = @{ OsDisk = @{ ManagedDisk = @{ Id = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Compute/disks/worker-osdisk' } }; DataDisks = @() }
                NetworkProfile = @{ NetworkInterfaces = @() }
            }
        }
        Mock Get-AzResourceGroup { @{ ResourceGroupName = 'DSC-Dev-rg'; Tags = $tags } }
        Mock Get-AzResource { $resources }
        Mock Remove-AzResourceGroup {}
        Mock Remove-AzResource {}
        Mock Remove-AzVM {}
        Mock Remove-AzDisk {}
        Mock Get-AzSnapshot { @() }
        Mock Remove-M365DscAgentPoolAgents {}
    }
    It 'Deletes the resource group when every worker resource has matching ownership tags' {
        & $cleanup
        Should -Invoke Remove-AzResourceGroup -Times 1 -Exactly -ParameterFilter { $Name -eq 'DSC-Dev-rg' }
        Should -Invoke Remove-AzVM -Times 0
    }
    It 'Preserves a group containing an unowned resource' {
        $resources += @{ Name = 'additional-resource'; Tags = @{} }
        & $cleanup
        Should -Invoke Remove-AzResourceGroup -Times 0
        Should -Invoke Remove-AzVM -Times 1 -Exactly
    }
    It 'Deletes an owned resource group on rerun after the VM has gone' {
        Mock Get-M365DscAgentVm { $null }
        & $cleanup
        Should -Invoke Remove-AzResourceGroup -Times 1 -Exactly -ParameterFilter { $Name -eq 'DSC-Dev-rg' }
        Should -Invoke Remove-AzVM -Times 0
        Should -Invoke Remove-M365DscAgentPoolAgents -Times 1 -Exactly
    }
    It 'reports a completed group deletion separately from an agent cleanup failure' {
        Mock Get-M365DscAgentVm { $null }
        Mock Remove-M365DscAgentPoolAgents { throw 'Azure DevOps HTTP 404' }
        { & $cleanup } | Should -Not -Throw
        Should -Invoke Remove-AzResourceGroup -Times 1 -Exactly
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { $Object -eq "Removed resource group 'DSC-Dev-rg'." }
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Worker cleanup is incomplete*Dev*HTTP 404*' }
        Should -Invoke Write-Host -Times 0 -Exactly -ParameterFilter { $Object -eq 'Finished worker cleanup.' }
    }
    It 'continues other environments after agent cleanup fails and reports an incomplete outcome at the end' {
        $EnvironmentName = @('Dev', 'Test')
        $datum.Global.Azure.Environments.Test = $datum.Global.Azure.Environments.Dev.Clone()
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResourceGroup {}
        Mock Remove-M365DscAgentPoolAgents {
            if ($EnvironmentName -eq 'Dev') { throw 'Azure DevOps HTTP 404' }
        }
        { & $cleanup } | Should -Not -Throw
        Should -Invoke Remove-M365DscAgentPoolAgents -Times 1 -Exactly -ParameterFilter { $EnvironmentName -eq 'Dev' }
        Should -Invoke Remove-M365DscAgentPoolAgents -Times 1 -Exactly -ParameterFilter { $EnvironmentName -eq 'Test' }
        Should -Invoke Get-M365DscAgentVm -Times 2 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Worker cleanup is incomplete*nonfatal*Dev*HTTP 404*' }
        Should -Invoke Write-Host -Times 0 -Exactly -ParameterFilter { $Object -eq 'Finished worker cleanup.' }
    }
    It 'leaves an unowned resource group untouched when the VM is missing' {
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResourceGroup { @{ ResourceGroupName = 'DSC-Dev-rg'; Tags = @{} } }
        & $cleanup
        Should -Invoke Get-AzResource -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
        Should -Invoke Remove-AzResource -Times 0
    }
    It 'finishes safely when both VM and expected group are absent' {
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResourceGroup {}
        & $cleanup
        Should -Invoke Remove-AzResourceGroup -Times 0
        Should -Invoke Remove-M365DscAgentPoolAgents -Times 1 -Exactly
    }
    It 'removes tagged worker support resources in dependency order while retaining unrelated resources' {
        Mock Get-M365DscAgentVm { $null }
        $script:remaining = [Collections.Generic.List[object]]::new()
        foreach ($item in @(
                @{ Name = 'LcmDSCDev-nat-pip'; ResourceType = 'Microsoft.Network/publicIPAddresses' }
                @{ Name = 'LcmDSCDev-nsg'; ResourceType = 'Microsoft.Network/networkSecurityGroups' }
                @{ Name = 'identity'; ResourceType = 'Microsoft.ManagedIdentity/userAssignedIdentities' }
                @{ Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways' }
                @{ Name = 'LcmDSCDev-vnet'; ResourceType = 'Microsoft.Network/virtualNetworks' }
            ))
        {
            $item.Tags = $tags
            $item.ResourceId = "/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/$($item.ResourceType)/$($item.Name)"
            $script:remaining.Add([pscustomobject]$item)
        }
        $script:remaining.Add([pscustomobject]@{
                Name = 'Bastion'; ResourceType = 'Microsoft.Network/bastionHosts'; Tags = @{}
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/bastionHosts/Bastion'
            })
        $script:removedNames = [Collections.Generic.List[string]]::new()
        Mock Get-AzResource {
            if ($ResourceId) { return @{ Properties = @{ subnets = @(@{ Name = 'default'; Properties = @{} }) } } }
            $script:remaining.ToArray()
        }
        Mock Read-Host { 'DELETE LcmDSCDev-vnet' }
        Mock Remove-AzResource {
            $resource = $script:remaining | Where-Object ResourceId -EQ $ResourceId | Select-Object -First 1
            $script:removedNames.Add($resource.Name)
            $null = $script:remaining.Remove($resource)
        }

        & $cleanup

        $script:removedNames.ToArray() | Should -Be @('LcmDSCDev-vnet', 'LcmDSCDev-nat', 'LcmDSCDev-nsg', 'LcmDSCDev-nat-pip', 'identity')
        $script:remaining.Count | Should -Be 1
        $script:remaining[0].Name | Should -Be 'Bastion'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'requires explicit confirmation for untagged name matches and removes the group only after they are gone' {
        Mock Get-M365DscAgentVm { $null }
        $script:remaining = [Collections.Generic.List[object]]::new()
        $script:remaining.Add([pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = @{}
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            })
        Mock Get-AzResource { $script:remaining.ToArray() }
        Mock Read-Host { 'DELETE LcmDSCDev-nat' }
        Mock Remove-AzResource { $script:remaining.Clear() }
        & $cleanup
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Delete reviewed resource' }
        Should -Invoke Remove-AzResource -Times 1 -Exactly
        Should -Invoke Remove-AzResourceGroup -Times 1 -Exactly
    }
    It 'leaves skipped or conflicting untagged matches and the group in place' {
        Mock Get-M365DscAgentVm { $null }
        $resources = @(
            [pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = @{}
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            }
            [pscustomobject]@{
                Name = 'LcmDSCDev-vnet'; ResourceType = 'Microsoft.Network/virtualNetworks'; Tags = @{ Project = 'other' }
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/virtualNetworks/LcmDSCDev-vnet'
            }
            [pscustomobject]@{
                Name = 'identity'; ResourceType = 'Microsoft.ManagedIdentity/userAssignedIdentities'; Tags = @{}
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/identity'
            }
        )
        Mock Read-Host { '' }
        & $cleanup
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Delete reviewed resource' }
        Should -Invoke Remove-AzResource -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'fails before deletion when a matching resource ID points outside the selected subscription' {
        Mock Get-M365DscAgentVm { $null }
        $resources = @([pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = @{}
                ResourceId = '/subscriptions/other/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            })
        { & $cleanup } | Should -Throw '*Unexpected resource ID*'
        Should -Invoke Remove-AzResource -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'retains a virtual network with additional subnets and its networking dependencies' {
        Mock Get-M365DscAgentVm { $null }
        $resources = @(
            [pscustomobject]@{
                Name = 'LcmDSCDev-vnet'; ResourceType = 'Microsoft.Network/virtualNetworks'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/virtualNetworks/LcmDSCDev-vnet'
            }
            [pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            }
            [pscustomobject]@{ Name = 'Bastion'; ResourceType = 'Microsoft.Network/bastionHosts'; Tags = @{} }
        )
        Mock Get-AzResource {
            if ($ResourceId) { return @{ Properties = @{ subnets = @(@{ Name = 'AzureBastionSubnet'; Properties = @{} }) } } }
            $resources
        }
        & $cleanup
        Should -Invoke Remove-AzResource -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'retains network dependencies when an operator skips the virtual network' {
        Mock Get-M365DscAgentVm { $null }
        $resources = @(
            [pscustomobject]@{
                Name = 'LcmDSCDev-vnet'; ResourceType = 'Microsoft.Network/virtualNetworks'; Tags = @{}
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/virtualNetworks/LcmDSCDev-vnet'
            }
            [pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            }
        )
        Mock Get-AzResource {
            if ($ResourceId) { return @{ Properties = @{ subnets = @(@{ Name = 'default'; Properties = @{} }) } } }
            $resources
        }
        Mock Read-Host { '' }
        & $cleanup
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Delete reviewed resource' }
        Should -Invoke Remove-AzResource -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'retains the NAT public IP when the operator skips the NAT gateway' {
        Mock Get-M365DscAgentVm { $null }
        $resources = @(
            [pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = @{}
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            }
            [pscustomobject]@{
                Name = 'LcmDSCDev-nat-pip'; ResourceType = 'Microsoft.Network/publicIPAddresses'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/publicIPAddresses/LcmDSCDev-nat-pip'
            }
        )
        Mock Read-Host { '' }
        & $cleanup
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Delete reviewed resource' }
        Should -Invoke Remove-AzResource -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'retains the virtual network and its dependencies when the network interface is skipped' {
        Mock Get-M365DscAgentVm { $null }
        $resources = @(
            [pscustomobject]@{
                Name = 'LcmDSCDev-nic'; ResourceType = 'Microsoft.Network/networkInterfaces'; Tags = @{}
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/networkInterfaces/LcmDSCDev-nic'
            }
            [pscustomobject]@{
                Name = 'LcmDSCDev-vnet'; ResourceType = 'Microsoft.Network/virtualNetworks'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/virtualNetworks/LcmDSCDev-vnet'
            }
            [pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            }
        )
        Mock Read-Host { '' }
        & $cleanup
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Delete reviewed resource' }
        Should -Invoke Get-AzResource -Times 0 -Exactly -ParameterFilter { $ResourceId }
        Should -Invoke Remove-AzResource -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'continues with tagged support-resource cleanup after removing a VM in a mixed group' {
        $script:remaining = [Collections.Generic.List[object]]::new()
        $script:remaining.Add([pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            })
        $script:remaining.Add([pscustomobject]@{ Name = 'Bastion'; ResourceType = 'Microsoft.Network/bastionHosts'; Tags = @{} })
        Mock Get-AzResource { $script:remaining.ToArray() }
        Mock Remove-AzResource {
            $resource = $script:remaining | Where-Object ResourceId -EQ $ResourceId | Select-Object -First 1
            $null = $script:remaining.Remove($resource)
        }
        & $cleanup
        Should -Invoke Remove-AzVM -Times 1 -Exactly
        Should -Invoke Remove-AzResource -Times 1 -Exactly -ParameterFilter { $ResourceId -like '*/natGateways/LcmDSCDev-nat' }
        $script:remaining.Count | Should -Be 1
        $script:remaining[0].Name | Should -Be 'Bastion'
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
    It 'reports resource deletion failure and stops cleanup' {
        Mock Get-M365DscAgentVm { $null }
        $resources = @(
            [pscustomobject]@{
                Name = 'LcmDSCDev-nat'; ResourceType = 'Microsoft.Network/natGateways'; Tags = $tags
                ResourceId = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Network/natGateways/LcmDSCDev-nat'
            }
            [pscustomobject]@{ Name = 'other'; ResourceType = 'Microsoft.Network/bastionHosts'; Tags = @{} }
        )
        Mock Remove-AzResource { throw 'Synthetic dependency failure' }
        { & $cleanup } | Should -Throw '*Failed to remove*Earlier removals were not rolled back*dependency failure*'
        Should -Invoke Remove-AzResourceGroup -Times 0
        Should -Invoke Remove-M365DscAgentPoolAgents -Times 0
    }
    It 'refuses worker cleanup when the Azure context is for a different subscription' {
        Mock Get-AzContext { @{ Tenant = @{ Id = 'tenant' }; Subscription = @{ Id = 'other' } } }
        { & $cleanup } | Should -Throw '*Azure context does not match*'
        Should -Invoke Get-M365DscAgentVm -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
        Should -Invoke Remove-AzResource -Times 0
    }
    It 'refuses worker cleanup when the tenant connection check fails' {
        Mock Test-M365DscConnection { $false }
        { & $cleanup } | Should -Throw '*connection mismatch*'
        Should -Invoke Get-M365DscIdentity -Times 0
        Should -Invoke Remove-AzResourceGroup -Times 0
    }
}
