BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    $fixture = Join-Path $TestDrive 'pipeline-inventory'
    $null = New-Item -ItemType Directory -Force -Path "$fixture\lab\Azure", "$fixture\output\RequiredModules"
    $scriptPath = Join-Path $fixture 'lab\Azure\99 Audit Pipeline Resources.ps1'
    Copy-Item "$repositoryRoot\lab\Azure\99 Audit Pipeline Resources.ps1" $scriptPath
    Copy-Item "$repositoryRoot\lab\InteractiveInput.ps1" "$fixture\lab\InteractiveInput.ps1"

    function Import-PowerShellDataFile { [CmdletBinding()]param($Path) }
    function New-DatumStructure { param($DefinitionFile) }
    function Open-M365DscSecretStore { param([switch]$ExistingOnly) }
    function Close-M365DscSecretStore {}
    function Get-M365DscSecret { param($Name) }
    function Test-M365DscSecret { param($Name) }
    function Get-M365DscDeploymentId {}
    function Get-M365DscAgentVmName { param($ProjectName, $EnvironmentName) "Lcm$ProjectName$EnvironmentName" }
    function Get-M365DscAgentIdentityName { param($ProjectName, $EnvironmentName) "Identity$EnvironmentName" }
    function Get-M365DscAgentVm { [CmdletBinding()]param($ProjectName, $EnvironmentName) }
    function Connect-AzAccount { [CmdletBinding()]param($Tenant, $Subscription, [switch]$UseDeviceAuthentication, $Scope, [switch]$Force) }
    function Disconnect-AzAccount { [CmdletBinding()]param($Scope) }
    function Connect-MgGraph { [CmdletBinding()]param($TenantId, $Scopes, [switch]$UseDeviceCode, $ContextScope, [switch]$NoWelcome) }
    function Disconnect-MgGraph {}
    function Get-MgContext { [CmdletBinding()]param() }
    function Get-AzContext {}
    function Get-AzResource { [CmdletBinding()]param($ResourceType) }
    function Get-AzRoleAssignment { [CmdletBinding()]param($ObjectId) }
    function Get-MgApplication { [CmdletBinding()]param($Filter, $Property, [switch]$All) }
    function Get-MgServicePrincipal { [CmdletBinding()]param($Filter, [switch]$All) }
    function Set-M365DscSecret { param($Name, $Value) }
}

Describe 'Pipeline resource inventory metadata' {
    BeforeEach {
        $connections = [Collections.Generic.List[object]]::new()
        $fixtureMetadata = @{
            Prod = @{ AzTenantName = 'prod.example'; AzTenantId = '11111111-1111-1111-1111-111111111111'; AzSubscriptionId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' }
            Dev = @{ AzTenantName = 'dev.example'; AzTenantId = '22222222-2222-2222-2222-222222222222'; AzSubscriptionId = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' }
            Test = @{ AzTenantName = 'test.example'; AzTenantId = '33333333-3333-3333-3333-333333333333'; AzSubscriptionId = 'cccccccc-cccc-cccc-cccc-cccccccccccc' }
        }
        $datum = @{ Global = @{
            ProjectSettings = @{ ProjectName = 'DSC'; OrganizationName = 'org'; RepositoryName = 'repo'; AgentPoolName = 'pool'; PersonalAccessToken = '' }
            Azure = @{ Environments = [ordered]@{
                Prod = [pscustomobject]@{ AzTenantName = 'prod.example' }
                Dev = [pscustomobject]@{ AzTenantName = 'dev.example' }
                Test = [pscustomobject]@{ AzTenantName = 'test.example' }
            } }
        } }
        Mock Import-PowerShellDataFile { @{} }
        Mock Import-Module {}
        Mock New-DatumStructure { $datum }
        Mock Open-M365DscSecretStore {}
        Mock Close-M365DscSecretStore {}
        Mock Get-M365DscSecret {
            $content = if ($Name -eq 'ProjectSettings') {
                @{ PersonalAccessToken = 'test-token' }
            }
            else { $fixtureMetadata[$Name.Substring('Environment/'.Length)] }
            ConvertTo-SecureString ($content | ConvertTo-Json -Depth 5 -Compress) -AsPlainText -Force
        }
        Mock Invoke-RestMethod { [pscustomobject]@{ value = @() } }
        Mock Get-M365DscDeploymentId { 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
        Mock Connect-AzAccount {
            $connections.Add(@{ Tenant = $Tenant; Subscription = $Subscription })
        }
        Mock Connect-MgGraph {}
        Mock Disconnect-AzAccount {}
        Mock Disconnect-MgGraph {}
        Mock Get-AzContext { @{ Tenant = @{ Id = $connections[-1].Tenant }; Subscription = @{ Id = $connections[-1].Subscription } } }
        Mock Get-MgContext { @{ TenantId = $connections[-1].Tenant } }
        Mock Get-M365DscAgentVm { $null }
        Mock Get-AzResource {}
        Mock Get-AzRoleAssignment {}
        Mock Get-MgApplication {}
        Mock Get-MgServicePrincipal {}
        Mock Test-M365DscSecret { $false }
        Mock Set-M365DscSecret { throw 'Inventory must not write KDBX records.' }
        Mock Write-Host {}
        Mock Write-Warning {}
        Mock Read-Host { '2' }
    }

    It 'uses each environment KDBX metadata after collecting Azure DevOps results without changing YAML objects' {
        & $scriptPath | Out-Null
        $connections.Count | Should -Be 3
        foreach ($name in 'Prod', 'Dev', 'Test') {
            @($connections | Where-Object {
                $_.Tenant -eq $fixtureMetadata[$name].AzTenantId -and
                $_.Subscription -eq $fixtureMetadata[$name].AzSubscriptionId
            }).Count | Should -Be 1
            $datum.Global.Azure.Environments[$name].PSObject.Properties['AzTenantId'] | Should -BeNullOrEmpty
        }
        Should -Invoke Connect-AzAccount -Times 3 -Exactly -ParameterFilter {
            $UseDeviceAuthentication -and $Scope -eq 'Process'
        }
        Should -Invoke Connect-MgGraph -Times 3 -Exactly -ParameterFilter {
            $UseDeviceCode -and $ContextScope -eq 'Process'
        }
    }

    It 'connects only to the selected environment using its own metadata' {
        & $scriptPath -EnvironmentName Dev | Out-Null
        $connections.Count | Should -Be 1
        $connections[0].Tenant | Should -Be $fixtureMetadata.Dev.AzTenantId
        $connections[0].Subscription | Should -Be $fixtureMetadata.Dev.AzSubscriptionId
        Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter {
            $UseDeviceAuthentication -and $Tenant -eq $fixtureMetadata.Dev.AzTenantId -and
            $Subscription -eq $fixtureMetadata.Dev.AzSubscriptionId
        }
        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter {
            $UseDeviceCode -and $TenantId -eq $fixtureMetadata.Dev.AzTenantId
        }
    }

    It 'allows cancellation after Azure device-code failure without trying Graph or another login mode' {
        Mock Connect-AzAccount { throw 'Device-code authentication blocked' }
        { & $scriptPath -EnvironmentName Dev } | Should -Throw '*Input cancelled*'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Device-code authentication blocked*' }
        Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $UseDeviceAuthentication }
        Should -Invoke Connect-MgGraph -Times 0
    }

    It 'allows cancellation after Graph device-code failure without a browser fallback' {
        Mock Connect-MgGraph { throw 'Graph device-code authentication blocked' }
        { & $scriptPath -EnvironmentName Dev } | Should -Throw '*Input cancelled*'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Graph device-code authentication blocked*' }
        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter { $UseDeviceCode }
        Should -Invoke Get-M365DscAgentVm -Times 0
    }

    It 'refuses to inspect Entra when Graph is connected to the wrong tenant' {
        Mock Get-MgContext { @{ TenantId = 'wrong-tenant' } }
        { & $scriptPath -EnvironmentName Dev } | Should -Throw '*Input cancelled*'
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Graph connected to an unexpected tenant*' }
        Should -Invoke Get-MgApplication -Times 0
    }

    It 'retries only the failed environment with fresh Azure device authentication and retains earlier results' {
        Mock Read-Host { '' }
        Mock Connect-AzAccount {
            $connections.Add(@{ Tenant = $Tenant; Subscription = $Subscription })
            if ($Tenant -eq $fixtureMetadata.Test.AzTenantId -and
                @($connections | Where-Object Tenant -EQ $Tenant).Count -eq 1) {
                throw 'Selected account has no subscription access'
            }
        }

        $output = & $scriptPath | Out-String -Width 400

        Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $Tenant -eq $fixtureMetadata.Prod.AzTenantId }
        Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $Tenant -eq $fixtureMetadata.Dev.AzTenantId }
        Should -Invoke Connect-AzAccount -Times 2 -Exactly -ParameterFilter {
            $Tenant -eq $fixtureMetadata.Test.AzTenantId -and $Subscription -eq $fixtureMetadata.Test.AzSubscriptionId -and
            $UseDeviceAuthentication -and $Scope -eq 'Process' -and $Force
        }
        Should -Invoke Disconnect-AzAccount -Times 1 -Exactly -ParameterFilter { $Scope -eq 'Process' }
        Should -Invoke Connect-MgGraph -Times 3 -Exactly
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*Selected account has no subscription access*another account*' }
        foreach ($name in 'Prod', 'Dev', 'Test') {
            $output | Should -Match "Azure\s+$name\s+Worker VM:"
        }
    }

    It 'retries Graph using another device-code sign-in without repeating Azure authentication' {
        $attempts = [Collections.Generic.List[string]]::new()
        Mock Read-Host { '1' }
        Mock Connect-MgGraph {
            $attempts.Add($TenantId)
            if ($attempts.Count -eq 1) { throw 'Graph account denied' }
        }

        & $scriptPath -EnvironmentName Dev | Out-Null

        Should -Invoke Connect-AzAccount -Times 1 -Exactly
        Should -Invoke Disconnect-AzAccount -Times 0
        Should -Invoke Connect-MgGraph -Times 2 -Exactly -ParameterFilter {
            $TenantId -eq $fixtureMetadata.Dev.AzTenantId -and $UseDeviceCode -and $ContextScope -eq 'Process'
        }
        Should -Invoke Disconnect-MgGraph -Times 2 -Exactly
    }

    It 'offers retry for a wrong Azure context before inspecting resources' {
        $contexts = [Collections.Generic.List[string]]::new()
        Mock Read-Host { 'retry' }
        Mock Get-AzContext {
            $contexts.Add('context')
            @{ Tenant = @{ Id = $connections[-1].Tenant }; Subscription = @{
                Id = $(if ($contexts.Count -eq 1) { 'wrong' } else { $connections[-1].Subscription })
            } }
        }

        & $scriptPath -EnvironmentName Dev | Out-Null

        Should -Invoke Connect-AzAccount -Times 2 -Exactly
        Should -Invoke Get-M365DscAgentVm -Times 1 -Exactly
    }

    It 'does not retry or reprompt authentication for a resource query failure' {
        Mock Get-M365DscAgentVm { throw 'Inventory query denied' }
        { & $scriptPath -EnvironmentName Dev } | Should -Throw '*Inventory query denied*'
        Should -Invoke Read-Host -Times 0
        Should -Invoke Connect-AzAccount -Times 1 -Exactly
        Should -Invoke Connect-MgGraph -Times 1 -Exactly
    }

    It 'rejects mismatched KDBX metadata before querying Azure DevOps or Azure' {
        $fixtureMetadata.Dev.AzTenantName = 'wrong.example'
        { & $scriptPath -EnvironmentName Dev } | Should -Throw '*metadata is missing or does not match*'
        Should -Invoke Invoke-RestMethod -Times 0
        Should -Invoke Connect-AzAccount -Times 0
    }

    It 'lists unbound Entra registrations and service principals as unverified candidates' {
        Mock Get-MgApplication {
            if ($Filter -eq "startsWith(displayName,'M365DscLcmApplication')") {
                [pscustomobject]@{ Id = 'object-one'; AppId = 'application-one'; DisplayName = 'M365DscLcmApplication-old-deployment' }
            }
        }
        Mock Get-MgServicePrincipal {
            if ($Filter -eq "startsWith(displayName,'M365DscLcmApplication')") {
                [pscustomobject]@{ Id = 'principal-one'; AppId = 'application-one'; DisplayName = 'M365DscLcmApplication-old-deployment' }
            }
        }
        $output = & $scriptPath -EnvironmentName Dev | Out-String -Width 400
        $output | Should -Match '(?s)Application binding: M365DscLcmApplication\s+Missing'
        $output | Should -Match '(?s)Application registration: M365DscLcmApplication\s+Review'
        $output | Should -Match '(?s)Service principal: M365DscLcmApplication\s+Review'
        $output | Should -Match 'M365DscLcmApplication-old-deployment; app ID: application-one; object ID: object-one'
        $output | Should -Match 'app ID: application-one; object ID: principal-one'
        $output | Should -Match 'ownership and pipeline use are unverified'
        Should -Invoke Set-M365DscSecret -Times 0
    }

    It 'reports no name-matching registration as missing without claiming there is no binding' {
        $output = & $scriptPath -EnvironmentName Dev | Out-String -Width 400
        $output | Should -Match '(?s)Application binding: M365DscSetupApplication\s+Missing'
        $output | Should -Match '(?s)Application registration: M365DscSetupApplication\s+Missing'
        $output | Should -Match '(?s)Service principal: M365DscSetupApplication\s+Missing'
        $output | Should -Match "No registration named 'M365DscSetupApplication'"
    }

    It 'reports all ambiguous matches without adopting one' {
        Mock Get-MgApplication {
            if ($Filter -eq "startsWith(displayName,'M365DscSetupApplication')") {
                [pscustomobject]@{ Id = 'first'; AppId = 'app-first'; DisplayName = 'M365DscSetupApplication' }
                [pscustomobject]@{ Id = 'second'; AppId = 'app-second'; DisplayName = 'M365DscSetupApplication' }
                [pscustomobject]@{ Id = 'unrelated'; AppId = 'app-unrelated'; DisplayName = 'M365DscSetupApplicationOther' }
            }
        }
        $output = & $scriptPath -EnvironmentName Dev | Out-String -Width 400
        $output | Should -Match 'Found 2 name-matching registration'
        $output | Should -Match 'app ID: app-first'
        $output | Should -Match 'app ID: app-second'
        $output | Should -Not -Match 'app ID: app-unrelated'
        Should -Invoke Set-M365DscSecret -Times 0
    }

    It 'reports a service principal even when no registration matches in the tenant' {
        Mock Get-MgServicePrincipal {
            if ($Filter -eq "startsWith(displayName,'M365DscExportApplication')") {
                [pscustomobject]@{ Id = 'principal-only'; AppId = 'external-app'; DisplayName = 'M365DscExportApplication' }
            }
        }
        $output = & $scriptPath -EnvironmentName Dev | Out-String -Width 400
        $output | Should -Match '(?s)Application registration: M365DscExportApplication\s+Missing'
        $output | Should -Match '(?s)Service principal: M365DscExportApplication\s+Review'
        $output | Should -Match 'app ID: external-app; object ID: principal-only'
    }

    It 'continues to identify a bound application by application ID' {
        $id = '11111111-2222-3333-4444-555555555555'
        Mock Test-M365DscSecret { $Name -eq 'Application/Dev/M365DscSetupApplication' }
        Mock Get-M365DscSecret {
            $content = if ($Name -eq 'ProjectSettings') {
                @{ PersonalAccessToken = 'test-token' } | ConvertTo-Json -Compress
            }
            elseif ($Name -like 'Environment/*') {
                $fixtureMetadata[$Name.Substring('Environment/'.Length)] | ConvertTo-Json -Compress
            }
            else { $id }
            ConvertTo-SecureString $content -AsPlainText -Force
        }
        Mock Get-MgApplication {
            if ($Filter -eq "appId eq '$id'") {
                [pscustomobject]@{ Id = 'app-object'; DisplayName = 'M365DscSetupApplication-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; KeyCredentials = @() }
            }
        }
        Mock Get-MgServicePrincipal {
            if ($Filter -eq "appId eq '$id'") {
                [pscustomobject]@{ Id = 'principal-object'; DisplayName = 'M365DscSetupApplication-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' }
            }
        }
        $output = & $scriptPath -EnvironmentName Dev | Out-String -Width 400
        $output | Should -Match '(?s)Application registration: M365DscSetupApplication\s+Present'
        $output | Should -Match 'KDBX-bound application and service principal match the current deployment'
        Should -Invoke Get-MgApplication -Times 1 -Exactly -ParameterFilter { $Filter -eq "appId eq '$id'" }
        Should -Invoke Get-MgApplication -Times 0 -Exactly -ParameterFilter { $Filter -like "startsWith(displayName,'M365DscSetupApplication*" }
    }

    It 'surfaces Graph lookup failures rather than reporting missing registrations' {
        Mock Get-MgApplication { throw 'Graph read denied' }
        { & $scriptPath -EnvironmentName Dev } | Should -Throw '*Graph read denied*'
        Should -Invoke Set-M365DscSecret -Times 0
    }
}
