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
        'pipelines\scripts\DscRuntime.psm1', 'pipelines\scripts\PipelineCredentials.psm1',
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

    $script:commandStubs = New-Module -Name WorkloadRuntimeTestCommands -ScriptBlock {
        function Write-Build { param($Color, $Message) }
        function Export-M365DSCConfiguration { param($Components, $ApplicationId, $TenantId, $Path, $CertificateThumbprint, $ApplicationSecret) }
        function Connect-ExchangeOnline { param($UserPrincipalName, $Credential) }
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
    Remove-Module DscRuntime, PipelineCredentials, MofConvert -ErrorAction SilentlyContinue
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

    It 'Rejects an operational build without AzureDevOps credentials before importing any consumer' {
        { . $script:actions.ConfigDataPreparation } | Should -Throw '*Operational Kdbx builds require*'
        Should -Invoke Import-Module -Times 0
    }

    It 'Rejects retired delivery before importing any consumer' {
        $env:M365DSC_CREDENTIAL_DELIVERY = 'KeyVault'
        { . $script:actions.ConfigDataPreparation } | Should -Throw '*Only AzureDevOps*'
        { . $script:actions.ExportTenantData } | Should -Throw '*Only AzureDevOps*'
        Should -Invoke Import-Module -Times 0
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

    It 'Rejects an export without AzureDevOps credentials instead of requesting cloud secrets' {
        { . $script:actions.ExportTenantData } | Should -Throw '*Kdbx export requires*'
        Should -Invoke Import-Module -Times 0
    }

    It 'Initializes export and MOF consumers without certificate provisioning helpers' {
        Mock Import-Module { [pscustomobject]@{ Version = '1.0' } } -ParameterFilter { $Name -notlike '*.psm1' }
        Mock Connect-ExchangeOnline {}
        . $script:actions.InitLab
        Get-Command Convert-MofToYaml -ErrorAction Stop | Should -Not -BeNullOrEmpty
        Should -Invoke Import-Module -Times 2 -Exactly -ParameterFilter { $Name -like '*\pipelines\scripts\*.psm1' }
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
        @{ Delivery = 'Metadata' }, @{ Delivery = 'AzureDevOps' }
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
            $env:M365DSC_CREDENTIAL_DELIVERY = 'AzureDevOps'
            Mock Get-M365DscPipelineTenantIdentifierMap {
                @{ 'dev.example.com' = 'Dev'; '01234567-89ab-cdef-0123-456789abcdef' = 'Dev' }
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
    BeforeEach {
        $script:previousContractVersion = $env:M365DSC_WORKLOAD_CONTRACT_VERSION
        $script:previousDelivery = $env:M365DSC_CREDENTIAL_DELIVERY
        $env:M365DSC_CREDENTIAL_DELIVERY = 'AzureDevOps'
    }
    AfterEach {
        $env:M365DSC_WORKLOAD_CONTRACT_VERSION = $script:previousContractVersion
        $env:M365DSC_CREDENTIAL_DELIVERY = $script:previousDelivery
    }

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

    It 'Rejects retired credential delivery before dependency restoration or runtime imports' {
        $env:M365DSC_WORKLOAD_CONTRACT_VERSION = '1'
        $env:M365DSC_CREDENTIAL_DELIVERY = 'KeyVault'
        { & "$script:workloadRoot\pipelines\scripts\TestBuildRuntime.ps1" } | Should -Throw '*Only AzureDevOps*'
    }
}

Describe 'Automated workload KDBX-only boundary' {
    It 'Contains no callable vault operations or operator database imports in workload tasks' {
        $repository = (Resolve-Path "$PSScriptRoot\..\..").Path
        foreach ($file in Get-ChildItem (Join-Path $repository 'pipelines'), (Join-Path $repository '.build') -Recurse -File |
            Where-Object Extension -In '.ps1', '.psm1')
        {
            $errors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors)
            $errors | Should -BeNullOrEmpty
            $commands = @($ast.FindAll({
                param($node)
                $node -is [Management.Automation.Language.CommandAst] -and (
                    $node.GetCommandName() -match '(?i)KeyVault' -or
                    ($node.GetCommandName() -eq 'Import-Module' -and
                        $node.Extent.Text -match '(?i)WorkloadKeyVault|Az\.KeyVault|lab[\\/].*Kdbx'))
            }, $true))
            $commands | Should -BeNullOrEmpty -Because "$($file.Name) must consume only published worker credentials"
        }
    }
}

