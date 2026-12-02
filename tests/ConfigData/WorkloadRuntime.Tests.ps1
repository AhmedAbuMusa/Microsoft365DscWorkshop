BeforeAll {
    $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
    $script:fixtureRoot = Join-Path $repositoryRoot "output\WorkloadRuntimeTests-$([guid]::NewGuid().ToString('N'))"
    $script:workloadRoot = Join-Path $script:fixtureRoot 'nested\workload'
    foreach ($directory in '.build\Export', 'pipelines\scripts', 'export', 'source\Global')
    {
        New-Item -ItemType Directory -Path (Join-Path $script:workloadRoot $directory) -Force | Out-Null
    }
    foreach ($path in '.build\ConfigDataPreparation.ps1', '.build\InitLab.ps1', '.build\DscConfigurationTasks.ps1',
        '.build\Export\ExportTenantData.ps1', '.build\Export\DeltaReport.ps1', '.build\Export\DeltaReport.Helpers.ps1',
        'pipelines\scripts\WorkloadKeyVault.psm1', 'pipelines\scripts\DscRuntime.psm1', 'pipelines\scripts\PipelineCredentials.psm1',
        'pipelines\scripts\TestBuildRuntime.ps1',
        'RequiredModules.psd1', 'export\ExportConfiguration.yml', 'export\MofConvert.psm1')
    {
        Copy-Item -LiteralPath (Join-Path $repositoryRoot $path) -Destination (Join-Path $script:workloadRoot $path)
    }
    Set-Content -LiteralPath "$script:workloadRoot\export\ExportConfiguration.yml" -Value 'DscResources: [AADApplication]'
    Add-Type -LiteralPath "$repositoryRoot\export\Kingsland.MofParser\Kingsland.MofParser.dll"
    New-Item -ItemType Directory -Path "$script:workloadRoot\export\Kingsland.MofParser" | Out-Null
    Copy-Item -LiteralPath "$repositoryRoot\export\Kingsland.MofParser\Kingsland.MofParser.dll" `
        -Destination "$script:workloadRoot\export\Kingsland.MofParser"
    Import-Module powershell-yaml -ErrorAction Stop
    Import-Module "$script:workloadRoot\pipelines\scripts\PipelineCredentials.psm1" -Force -ErrorAction Stop
    Import-Module "$script:workloadRoot\pipelines\scripts\WorkloadKeyVault.psm1" -Force -ErrorAction Stop

    $script:commandStubs = New-Module -Name WorkloadRuntimeTestCommands -ScriptBlock {
        function Write-Build { param($Color, $Message) }
        function Export-M365DSCConfiguration { param($Components, $ApplicationId, $TenantId, $Path, $CertificateThumbprint, $ApplicationSecret) }
        function Connect-ExchangeOnline { param($UserPrincipalName, $Credential) }
        function Get-AzKeyVault { param($VaultName, $ResourceGroupName) throw 'Unmocked cloud access' }
        function Get-AzKeyVaultSecret { param($VaultName, $Name) throw 'Unmocked cloud access' }
        function Get-AzResourceGroup { param($Name) throw 'Unmocked cloud access' }
        function Get-AzContext { throw 'Unmocked cloud access' }
        function Get-AzSubscription { param($TenantId) throw 'Unmocked cloud access' }
        function Connect-AzAccount { param([switch]$Identity, $AccountId, $Tenant) throw 'Unmocked cloud access' }
        function Set-AzContext { param($TenantId, $SubscriptionId) throw 'Unmocked cloud access' }
        function Test-DscConfiguration { param([switch]$Detailed) throw 'Unmocked DSC access' }
        function Get-DscLocalConfigurationManager { throw 'Unmocked DSC access' }
        function Join-M365DSCConfiguration { param($ConfigurationFile, $ConfigurationPath) }
        function New-M365DSCDeltaReport { param($Source, $Destination, $OutputPath, $Type, $DriftOnly) }
        Export-ModuleMember -Function *
    }
    Import-Module $script:commandStubs

    $script:actions = @{}
    function task { param($Name, [scriptblock]$Action) $script:actions[$Name] = $Action }
    $ProjectPath = $script:workloadRoot
    . "$ProjectPath\.build\ConfigDataPreparation.ps1"
    . "$ProjectPath\.build\Export\ExportTenantData.ps1"
    . "$ProjectPath\.build\Export\DeltaReport.ps1"
    . "$ProjectPath\.build\DscConfigurationTasks.ps1"
    . "$ProjectPath\.build\InitLab.ps1"

    function New-WorkloadRuntimeDatum {
        @{ Global = @{
                ProjectSettings = @{ ProjectName = 'Workshop' }
                Azure = @{ Environments = @{
                        Dev = @{ AzTenantName = 'dev.example.com'; HasExchangeOnline = $true; HasSharePointOnline = $false }
                        Test = @{ AzTenantName = 'test.example.com' }
                    } }
            } }
    }
    function Write-WorkloadRuntimeMetadata {
        $path = Join-Path $script:fixtureRoot 'metadata.json'
        @{
            projectName = 'Workshop'
            environments = @{
                Dev = @{
                    AzTenantName = 'dev.example.com'; AzTenantId = '01234567-89ab-cdef-0123-456789abcdef'
                    HasExchangeOnline = $true; HasSharePointOnline = $false
                    Identities = @(
                        @{ Name = 'M365DscLcmApplication'; ApplicationId = '11111111-2222-3333-4444-555555555555'; CertificateThumbprint = 'A' * 40 }
                        @{ Name = 'M365DscExportApplication'; ApplicationId = '22222222-2222-3333-4444-555555555555'; CertificateThumbprint = 'B' * 40 }
                    )
                }
            }
        } | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $path
        $path
    }
}

AfterAll {
    Remove-Module WorkloadKeyVault, DscRuntime, PipelineCredentials, MofConvert -ErrorAction SilentlyContinue
    Remove-Module $script:commandStubs -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $script:fixtureRoot -Recurse -Force
}

Describe 'Workload tasks with no provisioning checkout' {
    BeforeEach {
        $script:savedEnvironment = @{}
        foreach ($name in 'BuildEnvironment', 'M365DSC_CREDENTIAL_DELIVERY', 'M365DSC_SECRET_BACKEND', 'M365DSC_METADATA_PATH',
            'M365DSC_METADATA_PATHS', 'M365DSC_EXPORT_PFX_PATH', 'M365DSC_EXPORT_PFX_PASSWORD',
            'DeltaReportInputDirectory', 'DeltaReportOutputDirectory', 'DeltaReportSourceTenant', 'DeltaReportAnonymizeTenantIdentifiers')
        {
            $script:savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $null)
        }
        $ProjectPath = $BuildRoot = $script:workloadRoot
        $OutputDirectory = Join-Path $script:fixtureRoot 'output'
        $datum = New-WorkloadRuntimeDatum
        $env:BuildEnvironment = 'Dev'
        Mock Import-Module {
            if (-not (Test-Path -LiteralPath $Name -PathType Leaf)) { throw "Missing workload module '$Name'." }
        } -ParameterFilter { $Name -like '*\pipelines\scripts\*.psm1' }
    }
    AfterEach {
        foreach ($name in $script:savedEnvironment.Keys)
        {
            [Environment]::SetEnvironmentVariable($name, $script:savedEnvironment[$name])
        }
        Remove-Variable azBuildParameters -Scope Global -ErrorAction SilentlyContinue
    }

    It 'Builds from legacy metadata using only the workload consumer' {
        Test-Path "$ProjectPath\lab" | Should -BeFalse
        $env:M365DSC_METADATA_PATH = Write-WorkloadRuntimeMetadata
        . $script:actions.ConfigDataPreparation
        $global:azBuildParameters.Dev.AzTenantId | Should -Be '01234567-89ab-cdef-0123-456789abcdef'
        $global:azBuildParameters.Test.Identities | Should -HaveCount 2
        Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter { $Name -like '*\PipelineCredentials.psm1' }
    }

    It 'Uses the workload Key Vault consumer for build metadata without requesting credentials' {
        Mock Import-Module {} -ParameterFilter { $Name -like 'Az.*' }
        Mock Get-Module { $null } -ParameterFilter { $Name -like 'Az.*' }
        Mock Update-M365DscDatumFromKeyVault {
            $Datum.Global.Azure.Environments.Dev.AzTenantId = '01234567-89ab-cdef-0123-456789abcdef'
            $Datum
        }
        . $script:actions.ConfigDataPreparation
        $global:azBuildParameters.Dev.AzTenantId | Should -Be '01234567-89ab-cdef-0123-456789abcdef'
        Should -Invoke Update-M365DscDatumFromKeyVault -Times 1 -Exactly -ParameterFilter {
            $ManagedIdentity -and $EnvironmentName -eq 'Dev' -and -not $IncludeCredentials
        }
        Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter { $Name -like '*\WorkloadKeyVault.psm1' }
    }

    It 'Exports legacy metadata and cleans up its imported certificate after failure' {
        $env:M365DSC_METADATA_PATH = Write-WorkloadRuntimeMetadata
        $env:M365DSC_EXPORT_PFX_PATH = Join-Path $script:fixtureRoot 'export.pfx'
        $env:M365DSC_EXPORT_PFX_PASSWORD = 'synthetic-password'
        Mock Import-M365DscPipelineCertificate { @{ Imported = $true; Thumbprint = 'B' * 40 } }
        Mock Remove-M365DscPipelineCertificate {}
        Mock Export-M365DSCConfiguration { throw 'Synthetic export failure' }
        { . $script:actions.ExportTenantData } | Should -Throw '*Synthetic export failure*'
        Should -Invoke Import-M365DscPipelineCertificate -Times 1 -ParameterFilter { $ExpectedThumbprint -eq ('B' * 40) }
        Should -Invoke Remove-M365DscPipelineCertificate -Times 1 -ParameterFilter { $Certificate.Imported }
    }

    It 'Requests credentials only for the Key Vault export identity' {
        Mock Update-M365DscDatumFromKeyVault {
            $Datum.Global.Azure.Environments.Dev.AzTenantId = '01234567-89ab-cdef-0123-456789abcdef'
            $Datum.Global.Azure.Environments.Dev.Identities = @(
                @{ Name = 'M365DscExportApplication'; ApplicationId = 'export-app'; ApplicationSecret = 'synthetic-secret' }
            )
            $Datum
        }
        Mock Export-M365DSCConfiguration {}
        . $script:actions.ExportTenantData
        Should -Invoke Update-M365DscDatumFromKeyVault -Times 1 -Exactly -ParameterFilter {
            $ManagedIdentity -and $EnvironmentName -eq 'Dev' -and $IncludeCredentials -and $CredentialIdentityName -eq 'M365DscExportApplication'
        }
        Should -Invoke Export-M365DSCConfiguration -ParameterFilter { $ApplicationSecret -eq 'synthetic-secret' }
    }

    It 'Initializes export and MOF consumers without certificate provisioning helpers' {
        Mock Import-Module { [pscustomobject]@{ Version = '1.0' } } -ParameterFilter { $Name -notlike '*.psm1' }
        Mock Connect-ExchangeOnline {}
        . $script:actions.InitLab
        Get-Command Convert-MofToYaml -ErrorAction Stop | Should -Not -BeNullOrEmpty
        Should -Invoke Import-Module -Times 3 -Exactly -ParameterFilter { $Name -like '*\pipelines\scripts\*.psm1' }
        Should -Invoke Import-Module -Times 0 -ParameterFilter { $Name -match '(?i)[\\/]lab[\\/]|CertHelpers|AutomatedLab' }
    }

    It 'Loads deployment task helpers and uses the runtime status and LCM commands' {
        Mock Wait-DscLocalConfigurationManager {}
        Mock Write-M365DscStatusEvent {
            [pscustomobject]@{ InDesiredState = $true; ResourcesNotInDesiredState = @() }
        }
        . $script:actions.TestDscConfiguration
        Should -Invoke Wait-DscLocalConfigurationManager -Times 1 -Exactly
        Should -Invoke Write-M365DscStatusEvent -Times 1 -Exactly -ParameterFilter { $PassThru }
    }

    It 'Anonymizes delta reports through the workload <Delivery> consumer' -ForEach @(
        @{ Delivery = 'Metadata' }, @{ Delivery = 'KeyVault' }
    ) {
        $env:DeltaReportInputDirectory = Join-Path $script:fixtureRoot "exports-$Delivery"
        $env:DeltaReportOutputDirectory = Join-Path $script:fixtureRoot "reports-$Delivery"
        $env:DeltaReportSourceTenant = 'dev.example.com'
        $env:DeltaReportAnonymizeTenantIdentifiers = 'true'
        foreach ($tenant in 'dev.example.com', 'delta-report-test.onmicrosoft.com')
        {
            $directory = Join-Path $env:DeltaReportInputDirectory "$tenant\AADApplication"
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $directory 'M365TenantConfig.ps1') -Value 'Configuration Tenant {}'
        }
        Mock Join-M365DSCConfiguration { 'Configuration Merged {}' }
        Mock New-M365DSCDeltaReport {
            Set-Content -LiteralPath $OutputPath -Value 'dev.example.com 01234567-89ab-cdef-0123-456789abcdef delta-report-test.onmicrosoft.com'
        }
        if ($Delivery -eq 'Metadata')
        {
            $env:M365DSC_METADATA_PATH = Write-WorkloadRuntimeMetadata
        }
        else
        {
            $datum.Global.Azure | ConvertTo-Yaml | Set-Content "$ProjectPath\source\Global\Azure.yml"
            function New-DatumStructure { param($DefinitionFile) New-WorkloadRuntimeDatum }
            Mock Import-Module {} -ParameterFilter { $Name -like 'Az.*' }
            Mock Update-M365DscDatumFromKeyVault {
                $Datum.Global.Azure.Environments.Dev.AzTenantId = '01234567-89ab-cdef-0123-456789abcdef'
                $Datum
            }
        }
        . $script:actions.NewM365DscDeltaReport
        $reports = @(Get-ChildItem -LiteralPath $env:DeltaReportOutputDirectory -Filter *.html -Recurse)
        $reports | Should -HaveCount 1
        Get-Content -LiteralPath $reports[0].FullName -Raw | Should -Match 'Dev Dev Synthetic'
        if ($Delivery -eq 'Metadata')
        {
            @(Get-ChildItem -LiteralPath $env:DeltaReportOutputDirectory -Filter *.ps1 -Recurse) | Should -HaveCount 0
        }
        if ($Delivery -eq 'KeyVault')
        {
            Should -Invoke Update-M365DscDatumFromKeyVault -Times 1 -ParameterFilter {
                $ManagedIdentity -and -not $IncludeCredentials -and $EnvironmentName -eq 'Dev'
            }
        }
    }
}

Describe 'Workload Key Vault read contract' {
    BeforeEach {
        InModuleScope WorkloadKeyVault {
            $script:previousClientId = $env:AZURE_CLIENT_ID
            $env:AZURE_CLIENT_ID = 'agent-client'
            Mock Connect-AzAccount {}
            Mock Set-AzContext {}
            Mock Get-AzContext { @{ Tenant = @{ Id = 'tenant-id' }; Subscription = @{ Id = 'subscription-id' } } }
            Mock Get-AzSubscription { @{ Id = 'subscription-id'; State = 'Enabled' } }
        }
    }
    AfterEach { InModuleScope WorkloadKeyVault { $env:AZURE_CLIENT_ID = $script:previousClientId } }

    It 'Uses the configured user-assigned managed identity and active enabled subscription' {
        InModuleScope WorkloadKeyVault {
            $context = Connect-M365DscEnvironmentContext -TenantName dev.example.com -ManagedIdentity
            $context.Subscription.Id | Should -Be 'subscription-id'
            Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $Identity -and $AccountId -eq 'agent-client' }
            Should -Invoke Set-AzContext -Times 1 -Exactly -ParameterFilter { $TenantId -eq 'tenant-id' -and $SubscriptionId -eq 'subscription-id' }
        }
    }

    It 'Fails closed without a managed identity client ID' {
        InModuleScope WorkloadKeyVault {
            $env:AZURE_CLIENT_ID = ''
            { Connect-M365DscEnvironmentContext -TenantName dev.example.com -ManagedIdentity } | Should -Throw '*AZURE_CLIENT_ID*'
            Should -Invoke Connect-AzAccount -Times 0
        }
    }

    It 'Retains interactive tenant authentication and validated subscription selection' {
        InModuleScope WorkloadKeyVault {
            Mock Get-AzSubscription {
                @{ Id = 'first'; State = 'Enabled'; Name = 'First' }
                @{ Id = 'second'; State = 'Enabled'; Name = 'Second' }
                @{ Id = 'disabled'; State = 'Disabled' }
            }
            Mock Read-Host { '2' }
            Connect-M365DscEnvironmentContext -TenantName dev.example.com | Out-Null
            Should -Invoke Connect-AzAccount -Times 1 -Exactly -ParameterFilter { $Tenant -eq 'dev.example.com' -and -not $Identity }
            Should -Invoke Set-AzContext -Times 1 -Exactly -ParameterFilter { $SubscriptionId -eq 'second' }
        }
    }

    It 'Does not prompt when a managed identity cannot uniquely select an enabled subscription' {
        InModuleScope WorkloadKeyVault {
            Mock Get-AzSubscription { @{ Id = 'first'; State = 'Enabled' }; @{ Id = 'second'; State = 'Enabled' } }
            Mock Read-Host { throw 'Unexpected prompt' }
            { Connect-M365DscEnvironmentContext -TenantName dev.example.com -ManagedIdentity } | Should -Throw '*multiple subscriptions*'
            Should -Invoke Read-Host -Times 0
        }
    }

    It 'Honors the recorded RBAC vault even when a newer generation exists' {
        InModuleScope WorkloadKeyVault {
            $script:firstVault = Get-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId subscription-id
            $script:newerVault = Get-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId subscription-id -Generation 2
            Mock Get-AzResourceGroup { @{ Tags = @{ M365DscKeyVaultName = $script:firstVault } } }
            Mock Get-AzKeyVault {
                if ($VaultName) { @{ VaultName = $VaultName; EnableRbacAuthorization = $true } }
                else { @{ VaultName = $script:firstVault }; @{ VaultName = $script:newerVault }; @{ VaultName = 'unrelated' } }
            }
            Resolve-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId subscription-id |
                Should -Be $script:firstVault
        }
    }

    It 'Chooses the latest active RBAC generation without a recorded vault and rejects invalid tags' {
        InModuleScope WorkloadKeyVault {
            $script:firstVault = Get-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId subscription-id
            $script:newerVault = Get-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId subscription-id -Generation 2
            Mock Get-AzResourceGroup { @{ Tags = @{} } }
            Mock Get-AzKeyVault {
                if ($VaultName) { @{ VaultName = $VaultName; EnableRbacAuthorization = $true } }
                else { @{ VaultName = $script:firstVault }; @{ VaultName = $script:newerVault } }
            }
            Resolve-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId subscription-id |
                Should -Be $script:newerVault
            Mock Get-AzResourceGroup { @{ Tags = @{ M365DscKeyVaultName = 'unrelated' } } }
            { Resolve-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId subscription-id } |
                Should -Throw '*recorded*invalid*'
        }
    }

    It 'Rejects vault lookup in a different subscription' {
        InModuleScope WorkloadKeyVault {
            { Resolve-M365DscKeyVaultName -ProjectName Workshop -EnvironmentName Dev -TenantId tenant-id -SubscriptionId other } |
                Should -Throw '*does not match*'
        }
    }

    Context 'Metadata and export credential hydration' {
        BeforeEach {
            InModuleScope WorkloadKeyVault {
                Mock Resolve-M365DscKeyVaultName { 'runtime-vault' }
                Mock Test-M365DscKeyVaultSecret { $true }
                Mock Get-M365DscKeyVaultSecret {
                    $value = switch ($Name)
                    {
                        'environment-tenant-id' { 'tenant-id' }
                        'environment-tenant-name' { 'dev.example.com' }
                        'environment-subscription-id' { 'subscription-id' }
                        default { "value-for-$Name" }
                    }
                    ConvertTo-SecureString $value -AsPlainText -Force
                }
                $script:datum = @{ Global = @{ Azure = @{ Environments = @{
                                Dev = @{ AzTenantName = 'dev.example.com'; HasExchangeOnline = $true; HasSharePointOnline = $false }
                                Test = @{ AzTenantName = 'untouched' }
                            } } } }
            }
        }
        It 'Reads selected tenant and identity metadata without reading application secrets' {
            InModuleScope WorkloadKeyVault {
                $result = Update-M365DscDatumFromKeyVault -Datum $script:datum -ProjectName Workshop -EnvironmentName Dev -ManagedIdentity
                $result.Global.Azure.Environments.Dev.AzTenantId | Should -Be tenant-id
                $result.Global.Azure.Environments.Dev.HasExchangeOnline | Should -BeTrue
                $result.Global.Azure.Environments.Dev.HasSharePointOnline | Should -BeFalse
                $result.Global.Azure.Environments.Dev.Identities | Should -HaveCount 3
                $result.Global.Azure.Environments.Test.AzTenantName | Should -Be untouched
                Should -Invoke Get-M365DscKeyVaultSecret -Times 0 -ParameterFilter { $Name -like '*-secret' }
            }
        }
        It 'Reads only the requested export identity secret when credentials are enabled' {
            InModuleScope WorkloadKeyVault {
                $result = Update-M365DscDatumFromKeyVault -Datum $script:datum -ProjectName Workshop -EnvironmentName Dev `
                    -ManagedIdentity -IncludeCredentials -CredentialIdentityName M365DscExportApplication
                $export = $result.Global.Azure.Environments.Dev.Identities | Where-Object Name -EQ M365DscExportApplication
                $export.ApplicationSecret | Should -Be 'value-for-m365dscexportapplication-secret'
                Should -Invoke Get-M365DscKeyVaultSecret -Times 1 -Exactly -ParameterFilter { $Name -like '*-secret' }
            }
        }
        It 'Rejects mismatched tenant metadata before reading identities' {
            InModuleScope WorkloadKeyVault {
                Mock Get-M365DscKeyVaultSecret { ConvertTo-SecureString wrong-tenant -AsPlainText -Force } `
                    -ParameterFilter { $Name -eq 'environment-tenant-id' }
                { Update-M365DscDatumFromKeyVault -Datum $script:datum -ProjectName Workshop -EnvironmentName Dev -ManagedIdentity } |
                    Should -Throw '*does not match*'
                Should -Invoke Get-M365DscKeyVaultSecret -Times 0 -ParameterFilter { $Name -like '*-application-id' }
            }
        }
        It 'Rejects missing metadata and unknown environments without provisioning' {
            InModuleScope WorkloadKeyVault {
                Mock Test-M365DscKeyVaultSecret { $false }
                { Update-M365DscDatumFromKeyVault -Datum $script:datum -ProjectName Workshop -EnvironmentName Dev -ManagedIdentity } |
                    Should -Throw '*missing required environment metadata*'
                { Update-M365DscDatumFromKeyVault -Datum $script:datum -ProjectName Workshop -EnvironmentName Unknown -ManagedIdentity } |
                    Should -Throw '*Unknown environment*'
            }
        }
    }
}

Describe 'Workload DSC runtime status helpers' {
    It 'Reads desired state details from DSC and drift events without lab helpers' {
        InModuleScope DscRuntime {
            Mock Test-DscConfiguration {
                @{
                    InDesiredState = $false
                    ResourcesInDesiredState = @(@{ ResourceName = 'AADGroup'; InstanceName = 'Stable::[AADGroup]Stable' })
                    ResourcesNotInDesiredState = @(@{ ResourceName = 'AADGroup'; InstanceName = 'Drift::[AADGroup]Drift' })
                }

            }
            Mock Get-WinEvent {
                @{ Properties = @(@{ Value = '<M365DSCEvent><ConfigurationDrift><ParametersNotInDesiredState><Param Name="DisplayName"><DesiredValue>Expected</DesiredValue><CurrentValue>Actual</CurrentValue></Param></ParametersNotInDesiredState></ConfigurationDrift></M365DSCEvent>' }) }
            }
            $resources = @(Get-M365DscState)
            $resources | Should -HaveCount 2
            ($resources | Where-Object InDesiredState).ResourceId | Should -Be Stable
            $drift = $resources | Where-Object { -not $_.InDesiredState }
            $drift.ResourceId | Should -Be Drift
            $drift.Parameters.DesiredValue | Should -Be Expected
            $drift.Parameters.CurrentValue | Should -Be Actual
        }
    }
    It 'Waits for an active LCM operation without waiting for the worker process when requested' {
        InModuleScope DscRuntime {
            $script:lcmChecks = 0
            Mock Get-DscLocalConfigurationManager {
                $script:lcmChecks++
                @{ LCMState = if ($script:lcmChecks -lt 3) { 'Busy' } else { 'Idle' } }
            }
            Mock Start-Sleep {}
            Mock Get-PSHostProcessInfo { throw 'Unexpected process wait' }
            Wait-DscLocalConfigurationManager -DoNotWaitForProcessToFinish
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 5 }
            Should -Invoke Get-PSHostProcessInfo -Times 0
        }
    }
}

Describe 'Worker workload contract version preflight' {
    BeforeEach { $script:previousContractVersion = $env:M365DSC_WORKLOAD_CONTRACT_VERSION }
    AfterEach { $env:M365DSC_WORKLOAD_CONTRACT_VERSION = $script:previousContractVersion }

    It 'Accepts <Label> before checking existing dependency requirements' -ForEach @(
        @{ Label = 'legacy unset version'; ContractVersion = $null }
        @{ Label = 'version 1'; ContractVersion = '1' }
    ) {
        $env:M365DSC_WORKLOAD_CONTRACT_VERSION = $ContractVersion
        { & "$script:workloadRoot\pipelines\scripts\TestBuildRuntime.ps1" } | Should -Throw '*Required module folder*'
    }

    It 'Rejects unsupported version <ContractVersion> before loading dependencies' -ForEach @(
        @{ ContractVersion = '2' }, @{ ContractVersion = 'v1' }, @{ ContractVersion = ' ' }
    ) {
        $env:M365DSC_WORKLOAD_CONTRACT_VERSION = $ContractVersion
        { & "$script:workloadRoot\pipelines\scripts\TestBuildRuntime.ps1" } | Should -Throw '*Unsupported workload contract version*'
    }
}

