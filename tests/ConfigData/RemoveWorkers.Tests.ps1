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

    function Get-M365DscAgentVmName
    {
        param (
            [string]$ProjectName,
            [string]$EnvironmentName
        )

        return "Lcm$ProjectName$EnvironmentName"
    }
}

Describe 'Azure DevOps worker agent cleanup' {
    BeforeEach {
        $script:deletedAgentUris = @()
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
}

Describe 'Bicep worker resource group cleanup' {
    BeforeAll {
        $loop = $cleanupAst.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.ForEachStatementAst] -and
            $_.Extent.Text -like '*Removing worker identities and VMs*'
        }
        $cleanup = [scriptblock]::Create($loop.Extent.Text)
        function Write-M365DscEnvironmentContext { param($EnvironmentName, $TenantName, $TenantId, $SubscriptionId, $Operation) }
        function Connect-M365Dsc { [CmdletBinding()]param($TenantId, $TenantName, $SubscriptionId, $SkipExchangeOnline) }
        function Test-M365DscConnection { [CmdletBinding()]param($TenantId, $SubscriptionId, $SkipExchangeOnline) }
        function Set-AzContext { [CmdletBinding()]param($TenantId, $SubscriptionId) }
        function Get-M365DscAgentIdentityName { param($ProjectName, $EnvironmentName) 'identity' }
        function Get-M365DscIdentity { param($Name) }
        function Get-M365DscAgentVm { param($ProjectName, $EnvironmentName) }
        function Get-AzResourceGroup { [CmdletBinding()]param($Name) }
        function Get-AzResource { [CmdletBinding()]param($ResourceGroupName, $ResourceId, [switch]$ExpandProperties) }
        function Remove-AzResourceGroup { [CmdletBinding()]param($Name, [switch]$Force) }
        function Remove-AzVM { [CmdletBinding()]param($ResourceGroupName, $Name, [switch]$Force) }
        function Remove-AzDisk { [CmdletBinding()]param($ResourceGroupName, $DiskName, [switch]$Force) }
        function Get-AzSnapshot { [CmdletBinding()]param($ResourceGroupName) }
    }
    BeforeEach {
        $EnvironmentName = @('Dev')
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
        Mock Write-M365DscEnvironmentContext {}
        Mock Connect-M365Dsc {}
        Mock Test-M365DscConnection {}
        Mock Set-AzContext {}
        Mock Get-M365DscIdentity { $null }
        Mock Get-M365DscAgentVm {
            @{
                ResourceGroupName = 'DSC-Dev-rg'
                StorageProfile = @{ OsDisk = @{ ManagedDisk = @{ Id = '/subscriptions/subscription/resourceGroups/DSC-Dev-rg/providers/Microsoft.Compute/disks/worker-osdisk' } }; DataDisks = @() }
                NetworkProfile = @{ NetworkInterfaces = @() }
            }
        }
        Mock Get-AzResourceGroup { @{ Tags = $tags } }
        Mock Get-AzResource { $resources }
        Mock Remove-AzResourceGroup {}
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
}
