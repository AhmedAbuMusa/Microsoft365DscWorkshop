BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    $fixture = Join-Path $TestDrive 'app-cleanup'
    $null = New-Item -ItemType Directory -Force -Path "$fixture\lab\Azure", "$fixture\lab\Secrets\Kdbx", "$fixture\output\RequiredModules"
    Copy-Item "$repositoryRoot\lab\Azure\98 Cleanup App Registrations.ps1" "$fixture\lab\Azure\98 Cleanup App Registrations.ps1"
    Set-Content "$fixture\lab\BootstrapCheckpointStore.ps1" '# checkpoint functions are mocked'
    $scriptPath = "$fixture\lab\Azure\98 Cleanup App Registrations.ps1"

    function New-DatumStructure { param($DefinitionFile) }
    function Open-M365DscSecretStore { param([switch]$ExistingOnly) }
    function Get-M365DscDeploymentId {}
    function Test-M365DscSecret { param($Name) }
    function Get-M365DscSecret { param($Name) }
    function Get-M365DscAgentVmName { param($ProjectName, $EnvironmentName) "Lcm$ProjectName$EnvironmentName" }
    function Connect-M365Dsc { [CmdletBinding()]param($TenantId, $TenantName, $SubscriptionId, $SkipExchangeOnline) }
    function Test-M365DscConnection { [CmdletBinding()]param($TenantId, $SubscriptionId, $SkipExchangeOnline) }
    function Disconnect-M365Dsc { [CmdletBinding()]param([switch]$KeepAzureContext) }
    function Get-M365DscAgentVm { param($ProjectName, $EnvironmentName) }
    function Get-M365DscBootstrapCheckpointBinding { param($RepositoryRoot, $CheckpointDirectory) }
    function Get-MgApplication { [CmdletBinding()]param($Filter, [switch]$All) }
    function Get-MgServicePrincipal { [CmdletBinding()]param($Filter, [switch]$All) }
    function Get-M365DscIdentity { param($Name) }
    function Remove-M365DscIdentityPermission { [CmdletBinding()]param($Identity, [switch]$SkipGraphApiPermissions) }
    function Get-MgServicePrincipalAppRoleAssignment { [CmdletBinding()]param($ServicePrincipalId, [switch]$All) }
    function Remove-MgServicePrincipalAppRoleAssignment { [CmdletBinding()]param($ServicePrincipalId, $AppRoleAssignmentId) }
    function Get-MgRoleManagementDirectoryRoleAssignment { [CmdletBinding()]param($Filter, [switch]$All) }
    function Remove-MgRoleManagementDirectoryRoleAssignment { [CmdletBinding()]param($UnifiedRoleAssignmentId) }
    function Get-AzRoleAssignment { [CmdletBinding()]param($ObjectId, $RoleDefinitionName, $Scope) }
    function Remove-AzRoleAssignment { [CmdletBinding()]param($InputObject, [switch]$PassThru) }
    function Remove-ServicePrincipal { [CmdletBinding()]param($Identity, [switch]$Confirm) }
    function Remove-MgServicePrincipal { [CmdletBinding()]param($ServicePrincipalId) }
    function Remove-MgApplication { [CmdletBinding()]param($ApplicationId) }
    function Remove-M365DscApplicationBinding { param($EnvironmentName, $IdentityName, $ApplicationId) }
}

Describe 'Azure app registration cleanup' {
    BeforeEach {
        $id = '11111111-1111-1111-1111-111111111111'
        $fixtureBindings = @{ 'Application/Dev/M365DscSetupApplication' = $id }
        $datum = @{ Global = @{
            ProjectSettings = @{ ProjectName = 'DSC'; OrganizationName = 'org'; AgentPoolName = 'pool'; PersonalAccessToken = 'test-token' }
            Azure = @{ Environments = @{
                Dev = @{ AzTenantName = 'dev.example'; AzTenantId = 'tenant'; AzSubscriptionId = 'subscription'; HasExchangeOnline = $false }
                Test = @{ AzTenantName = 'test.example'; AzTenantId = 'tenant2'; AzSubscriptionId = 'subscription2'; HasExchangeOnline = $false }
            } }
        } }
        Mock Import-Module {}
        Mock Write-Host {}
        Mock Write-Warning {}
        Mock New-DatumStructure { $datum }
        Mock Open-M365DscSecretStore {}
        Mock Get-M365DscDeploymentId { 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
        Mock Test-M365DscSecret { $fixtureBindings.ContainsKey($Name) }
        Mock Get-M365DscSecret {
            $content = if ($Name -eq 'ProjectSettings') {
                @{ PersonalAccessToken = 'test-token' } | ConvertTo-Json -Compress
            }
            elseif ($Name -like 'Environment/*') {
                $datum.Global.Azure.Environments[$Name.Substring('Environment/'.Length)] | ConvertTo-Json -Compress
            }
            else { $fixtureBindings[$Name] }
            ConvertTo-SecureString $content -AsPlainText -Force
        }
        Mock Connect-M365Dsc {}
        Mock Test-M365DscConnection { $true }
        Mock Disconnect-M365Dsc {}
        Mock Get-M365DscAgentVm { $null }
        Mock Get-M365DscBootstrapCheckpointBinding { $null }
        Mock Invoke-RestMethod {
            if ($Uri -match '/pools\?') { @{ value = @(@{ id = 1; name = 'pool' }) } }
            else { @{ value = @() } }
        }
        Mock Get-MgApplication { @{ Id = 'app-object'; AppId = $id; DisplayName = 'M365DscSetupApplication-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' } }
        Mock Get-MgServicePrincipal { @{ Id = 'principal'; AppId = $id; DisplayName = 'M365DscSetupApplication-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' } }
        Mock Get-M365DscIdentity { @{ AppId = $id; AppPrincipalId = 'principal'; ExchangePrincipalId = $null } }
        Mock Remove-M365DscIdentityPermission {}
        Mock Get-MgServicePrincipalAppRoleAssignment { @{ Id = 'graph-grant' } }
        Mock Remove-MgServicePrincipalAppRoleAssignment {}
        Mock Get-MgRoleManagementDirectoryRoleAssignment { @{ Id = 'directory-grant' } }
        Mock Remove-MgRoleManagementDirectoryRoleAssignment {}
        Mock Get-AzRoleAssignment { @{ Scope = '/subscriptions/subscription' } }
        Mock Remove-AzRoleAssignment { $true }
        Mock Remove-ServicePrincipal {}
        Mock Remove-MgServicePrincipal {}
        Mock Remove-MgApplication {}
        Mock Remove-M365DscApplicationBinding {}
    }

    It 'Removes the bound application, its grants and binding after checking workers and agents' {
        & $scriptPath -EnvironmentName Dev -Confirm:$false
        Should -Invoke Open-M365DscSecretStore -Times 1 -Exactly -ParameterFilter { $ExistingOnly }
        Should -Invoke Get-M365DscAgentVm -Times 1 -Exactly
        Should -Invoke Remove-MgServicePrincipalAppRoleAssignment -Times 1 -Exactly -ParameterFilter { $AppRoleAssignmentId -eq 'graph-grant' }
        Should -Invoke Remove-MgRoleManagementDirectoryRoleAssignment -Times 1 -Exactly -ParameterFilter { $UnifiedRoleAssignmentId -eq 'directory-grant' }
        Should -Invoke Remove-AzRoleAssignment -Times 1 -Exactly
        Should -Invoke Remove-MgServicePrincipal -Times 1 -Exactly -ParameterFilter { $ServicePrincipalId -eq 'principal' }
        Should -Invoke Remove-MgApplication -Times 1 -Exactly -ParameterFilter { $ApplicationId -eq 'app-object' }
        Should -Invoke Remove-M365DscApplicationBinding -Times 1 -Exactly -ParameterFilter { $EnvironmentName -eq 'Dev' -and $ApplicationId -eq $id }
    }
    It 'stops without contacting Azure DevOps when no selected app has a KDBX binding' {
        $fixtureBindings.Clear()
        & $scriptPath -EnvironmentName Dev -Confirm:$false
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*No KDBX-bound app registrations*remove-unbound-apps*' }
        Should -Invoke Get-M365DscSecret -Times 0 -Exactly -ParameterFilter { $Name -eq 'ProjectSettings' }
        Should -Invoke Invoke-RestMethod -Times 0
        Should -Invoke Connect-M365Dsc -Times 0
        Should -Invoke Remove-MgApplication -Times 0
        Should -Invoke Get-M365DscBootstrapCheckpointBinding -Times 0
    }
    It 'reports an Azure DevOps 404 during <Stage> lookup without treating it as a missing pool' -ForEach @(
        @{ Stage = 'pool' }
        @{ Stage = 'agent' }
    ) {
        Mock Invoke-RestMethod {
            if ($Stage -eq 'agent' -and $Uri -match '/pools\?') {
                return @{ value = @(@{ id = 1; name = 'pool' }) }
            }
            throw [System.Net.Http.HttpRequestException]::new('Synthetic 404', $null, [System.Net.HttpStatusCode]::NotFound)
        }
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*agent lookup returned HTTP 404*Verify the organization name and PAT access*'
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'propagates Azure DevOps errors other than 404' {
        Mock Invoke-RestMethod {
            throw [System.Net.Http.HttpRequestException]::new('Synthetic 403', $null, [System.Net.HttpStatusCode]::Forbidden)
        }
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*Synthetic 403*'
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'Refuses to delete an application shared by an unselected environment' {
        $fixtureBindings['Application/Test/M365DscSetupApplication'] = $id
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*also bound to unselected environment*'
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'Rejects tenant metadata that does not match the configured environment' {
        Mock Get-M365DscSecret {
            $content = if ($Name -eq 'ProjectSettings') {
                @{ PersonalAccessToken = 'test-token' } | ConvertTo-Json -Compress
            }
            elseif ($Name -like 'Environment/*') {
                @{ AzTenantName = 'wrong.example'; AzTenantId = 'tenant'; AzSubscriptionId = 'subscription' } | ConvertTo-Json -Compress
            }
            else { $fixtureBindings[$Name] }
            ConvertTo-SecureString $content -AsPlainText -Force
        }
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*does not match the configured tenant*'
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'Refuses to proceed while a worker VM exists' {
        Mock Get-M365DscAgentVm { @{ Name = 'LcmDSCDev' } }
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*Worker VM*still exists*'
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'Checks every selected environment before deleting any application' {
        Mock Get-M365DscAgentVm { if ($EnvironmentName -eq 'Test') { @{ Name = 'LcmDSCTest' } } }
        { & $scriptPath -EnvironmentName Dev,Test -Confirm:$false } | Should -Throw '*Worker VM*still exists*'
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'Refuses to proceed while an Azure DevOps agent record exists' {
        Mock Invoke-RestMethod {
            if ($Uri -match '/pools\?') { @{ value = @(@{ id = 1; name = 'pool' }) } }
            else { @{ value = @(@{ name = 'LcmDSCDev-1'; status = 'offline' }) } }
        }
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*agent records remain*'
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'Rejects an application whose name does not match the deployment binding' {
        Mock Get-MgApplication { @{ Id = 'app-object'; AppId = $id; DisplayName = 'unrelated' } }
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*does not uniquely match*'
        Should -Invoke Remove-MgApplication -Times 0
        Should -Invoke Remove-M365DscApplicationBinding -Times 0
    }
    It 'Retains the application and binding when permission removal fails' {
        Mock Remove-MgServicePrincipalAppRoleAssignment { throw 'Synthetic permission failure' }
        { & $scriptPath -EnvironmentName Dev -Confirm:$false } | Should -Throw '*Synthetic permission failure*'
        Should -Invoke Remove-MgServicePrincipal -Times 0
        Should -Invoke Remove-MgApplication -Times 0
        Should -Invoke Remove-M365DscApplicationBinding -Times 0
    }
    It 'Finishes a retry after the application and principal were already removed' {
        Mock Get-MgApplication { $null }
        Mock Get-MgServicePrincipal { $null }
        & $scriptPath -EnvironmentName Dev -Confirm:$false
        Should -Invoke Remove-M365DscApplicationBinding -Times 1 -Exactly
        Should -Invoke Remove-MgApplication -Times 0
    }
    It 'Continues when the principal has no remaining grants' {
        Mock Get-MgServicePrincipalAppRoleAssignment { $null }
        Mock Get-MgRoleManagementDirectoryRoleAssignment { $null }
        Mock Get-AzRoleAssignment { $null }
        & $scriptPath -EnvironmentName Dev -Confirm:$false
        Should -Invoke Remove-MgServicePrincipalAppRoleAssignment -Times 0
        Should -Invoke Remove-MgRoleManagementDirectoryRoleAssignment -Times 0
        Should -Invoke Remove-AzRoleAssignment -Times 0
        Should -Invoke Remove-MgApplication -Times 1 -Exactly
    }
    It 'Does not delete applications or bindings during WhatIf' {
        & $scriptPath -EnvironmentName Dev -WhatIf
        Should -Invoke Remove-MgApplication -Times 0
        Should -Invoke Remove-M365DscApplicationBinding -Times 0
        Should -Invoke Get-M365DscBootstrapCheckpointBinding -Times 0
    }
}

Describe 'App cleanup checkpoint invalidation' {
    BeforeAll {
        . "$repositoryRoot\lab\BootstrapCheckpointStore.ps1"
        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
        $function = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Open-CleanupCheckpointLease'
        }, $true)
        . ([scriptblock]::Create($function.Extent.Text))
    }
    It 'Invalidates app-dependent phases and holds the bootstrap writer lease' {
        $original = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path $TestDrive 'checkpoints'
        try {
            $directory = Join-Path $env:LOCALAPPDATA 'Microsoft365DscWorkshop\AzureLabBootstrap'
            $deployment = 'a' * 64
            $path = Join-Path $directory "deployments\$deployment\current.json"
            Set-M365DscBootstrapCheckpointBinding -RepositoryRoot $fixture -CheckpointDirectory $directory -DeploymentId $deployment
            Write-M365DscBootstrapStoreJson -Path $path -Data @{
                SchemaVersion = 4; DeploymentId = $deployment; Fingerprint = ('b' * 64)
                CompletedStages = @('prepare-machine', 'register-applications', 'configure-devops')
                StageStates = @{ 'register-applications' = @{ Status = 'Completed' } }
                CurrentStage = 'register-applications'
            }
            $lease = Open-CleanupCheckpointLease -RepositoryRoot $fixture
            try {
                $checkpoint = Read-M365DscBootstrapStoreJson $path
                $checkpoint.CompletedStages | Should -Contain 'prepare-machine'
                $checkpoint.CompletedStages | Should -Not -Contain 'register-applications'
                $checkpoint.CompletedStages | Should -Not -Contain 'configure-devops'
                $checkpoint.StageStates.Contains('register-applications') | Should -BeFalse
                $checkpoint.CurrentStage | Should -BeNullOrEmpty
                { [IO.File]::Open((Join-Path (Split-Path $path) 'bootstrap.lock'), 'Open', 'ReadWrite', 'None') } | Should -Throw
            }
            finally { $lease.Dispose() }
        }
        finally { $env:LOCALAPPDATA = $original }
    }
}
