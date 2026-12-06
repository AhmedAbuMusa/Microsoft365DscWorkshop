BeforeAll {
    Import-Module powershell-yaml -ErrorAction Stop
    . "$PSScriptRoot\..\..\lab\Azure\PipelineCredentials.ps1"
    . "$PSScriptRoot\..\..\lab\Azure\PipelineConfiguration.ps1"

    $tokens = $null
    $parseErrors = $null
    $bootstrap = [Management.Automation.Language.Parser]::ParseFile(
        "$PSScriptRoot\..\..\lab\Start Azure Lab.ps1", [ref]$tokens, [ref]$parseErrors)
    foreach ($function in $bootstrap.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in 'Get-PipelineRepositoryIssues', 'Sync-PipelineRepositoryConfiguration'
    }, $true))
    {
        . ([scriptblock]::Create($function.Extent.Text))
    }
    $projectContent = Get-Content -LiteralPath "$PSScriptRoot\..\..\lab\Azure\20 Configure AzDo Project.ps1" -Raw
    $start = $projectContent.IndexOf("Write-Host 'Configuring shared pipelines and credential initialization.'")
    $end = $projectContent.IndexOf('#                  Creating pipelines', $start)
    $configureWorkload = [scriptblock]::Create($projectContent.Substring($start, $end - $start))

    function Invoke-TestWorkloadGit {
        param([string[]]$Arguments)
        $result = & git @Arguments
        if ($LASTEXITCODE -ne 0) { throw "Fixture Git command failed: $($Arguments -join ' ')" }
        $result
    }

    function Set-TestWorkloadContract {
        param([string]$Root, [string]$WorkloadRoot = '.', [string[]]$Delivery = @('AzureDevOps'))
        @{
            contractVersion = 1
            workloadRoot = $WorkloadRoot
            credentialDelivery = @($Delivery)
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Root 'M365Dsc.Workload.json')
        $contentRoot = if ($WorkloadRoot -eq '.') { $Root } else { Join-Path $Root $WorkloadRoot.Replace('/', '\') }
        New-Item -ItemType Directory -Path $contentRoot -Force | Out-Null
    }

    function Initialize-TestWorkload {
        param([string]$Root)
        $paths = @(
            Get-M365DscPipelineCredentialAssetPaths
            'build.ps1', 'build.yaml', 'RequiredModules.psd1', 'source\Datum.yml'
            'pipelines\buildTemplate.yml', 'pipelines\Troubleshooting\winrmDiagnostics.yml'
            foreach ($name in 'build', 'export', 'push', 'reapply', 'test', 'deltaReport') { "pipelines\$name.yml" }
        ) | Select-Object -Unique
        foreach ($path in $paths)
        {
            $destination = Join-Path $Root $path
            New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
            'workload-owned runtime' | Set-Content -LiteralPath $destination
        }
        foreach ($name in 'build', 'export', 'push', 'reapply', 'test', 'deltaReport')
        {
            @'
trigger: none
parameters:
- name: poolName
  type: string
  default: OriginalPool
- name: environments
  type: stringList
  values: [Dev, Test]
  default: [Dev]
variables:
  unrelated: retained
stages:
- template: buildTemplate.yml
  parameters:
    poolName: ${{ parameters.poolName }}
'@ | Set-Content -LiteralPath (Join-Path $Root "pipelines\$name.yml")
        }
    }
}

Describe 'Workload integration contract and legacy layout' {
    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $source = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $root, "$source\source\Global" -Force | Out-Null
        @{
            ProjectName = 'Workshop'
            PersonalAccessToken = '<StoredInKdbx>'
            BuildAgents = @{ Password = '<StoredInKdbx>' }
        } | ConvertTo-Yaml | Set-Content -LiteralPath "$source\source\Global\ProjectSettings.yml"
        @{ Environments = @{ Dev = @{
            AzTenantName = 'synthetic.onmicrosoft.com'
            HasSharePointOnline = $false
            HasExchangeOnline = $false
            Identities = @(@{ Name = 'M365DscExportApplication' })
        } } } | ConvertTo-Yaml | Set-Content -LiteralPath "$source\source\Global\Azure.yml"
    }

    It 'Preserves flat legacy repositories without requiring a manifest or changing their files' {
        $contract = Get-M365DscWorkloadContract -RepositoryRoot $root
        $contract.IsLegacy | Should -BeTrue
        $contract.Root | Should -Be $root
        $contract.CredentialDelivery | Should -Be @('AzureDevOps')
        Get-M365DscWorkloadConfigurationPaths -Contract $contract |
            Should -Be @('source/Global/ProjectSettings.yml', 'source/Global/Azure.yml')
        @(Get-ChildItem $root -Force) | Should -HaveCount 0
    }

    It 'Supports a workload-only repository and a nested workload component without requiring provisioning files' -ForEach @(
        @{ RelativeRoot = '.' }, @{ RelativeRoot = 'workloads' }
    ) {
        Set-TestWorkloadContract -Root $root -WorkloadRoot $RelativeRoot
        $contract = Get-M365DscWorkloadContract -RepositoryRoot $root
        Initialize-TestWorkload -Root $contract.Root
        $contract.IsLegacy | Should -BeFalse
        $contract.ContractVersion | Should -Be 1
        Get-PipelineRepositoryIssues -RepositoryPath $root -Backend Kdbx -SourceRoot $source | Should -BeNullOrEmpty
        Test-Path (Join-Path $contract.Root 'lab') | Should -BeFalse
        if ($RelativeRoot -ne '.')
        {
            Get-M365DscWorkloadConfigurationPaths -Contract $contract |
                Should -Be @('workloads/source/Global/ProjectSettings.yml', 'workloads/source/Global/Azure.yml')
            Get-M365DscWorkloadPipelinePath -Contract $contract -Name build | Should -Be 'workloads/pipelines/build.yml'
            Get-M365DscWorkloadPipelinePath -Contract $contract -Name winrmDiagnostics |
                Should -Be 'workloads/pipelines/Troubleshooting/winrmDiagnostics.yml'
        }
    }

    It 'Rejects invalid or unsupported contracts instead of silently using the legacy adapter: <Case>' -ForEach @(
        @{ Case = 'unsupported version'; Json = '{"contractVersion":2,"workloadRoot":".","credentialDelivery":["KeyVault"]}' }
        @{ Case = 'noninteger version'; Json = '{"contractVersion":true,"workloadRoot":".","credentialDelivery":["KeyVault"]}' }
        @{ Case = 'unknown fields'; Json = '{"contractVersion":1,"workloadRoot":".","credentialDelivery":["KeyVault"],"extra":true}' }
        @{ Case = 'traversal'; Json = '{"contractVersion":1,"workloadRoot":"../outside","credentialDelivery":["KeyVault"]}' }
        @{ Case = 'rooted path'; Json = '{"contractVersion":1,"workloadRoot":"C:\\outside","credentialDelivery":["KeyVault"]}' }
        @{ Case = 'missing delivery'; Json = '{"contractVersion":1,"workloadRoot":"."}' }
        @{ Case = 'retired vault delivery'; Json = '{"contractVersion":1,"workloadRoot":".","credentialDelivery":["KeyVault"]}' }
        @{ Case = 'mixed delivery'; Json = '{"contractVersion":1,"workloadRoot":".","credentialDelivery":["KeyVault","AzureDevOps"]}' }
        @{ Case = 'duplicate delivery'; Json = '{"contractVersion":1,"workloadRoot":".","credentialDelivery":["AzureDevOps","AzureDevOps"]}' }
        @{ Case = 'unsupported delivery'; Json = '{"contractVersion":1,"workloadRoot":".","credentialDelivery":["Kdbx"]}' }
        @{ Case = 'scalar delivery'; Json = '{"contractVersion":1,"workloadRoot":".","credentialDelivery":"KeyVault"}' }
        @{ Case = 'empty contract'; Json = '' }
        @{ Case = 'malformed JSON'; Json = '{' }
    ) {
        $Json | Set-Content -LiteralPath (Join-Path $root 'M365Dsc.Workload.json')
        { Get-M365DscWorkloadContract -RepositoryRoot $root } | Should -Throw
    }

    It 'Checks the requested credential delivery and missing workload-owned inputs before configuration' {
        Set-TestWorkloadContract -Root $root -Delivery AzureDevOps
        Initialize-TestWorkload -Root $root
        { Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev -PoolName Pool -CredentialDelivery KeyVault } |
            Should -Throw '*AzureDevOps*'
        Remove-Item -LiteralPath (Join-Path $root 'pipelines\scripts\PipelineCredentials.psm1')
        Get-PipelineRepositoryIssues -RepositoryPath $root -Backend Kdbx -SourceRoot $source |
            Should -Match 'PipelineCredentials.psm1'
    }

    It 'Never publishes [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)-owned runtime assets into a contract-aware workload' {
        Set-TestWorkloadContract -Root $root -WorkloadRoot workloads
        $contract = Get-M365DscWorkloadContract -RepositoryRoot $root
        Initialize-TestWorkload -Root $contract.Root
        Mock git { throw 'No Git mutation should occur for a contract-owned runtime.' }
        $before = Get-FileHash -LiteralPath (Join-Path $contract.Root 'pipelines\scripts\PipelineCredentials.psm1')
        Sync-M365DscPipelineCredentialAssets -SourceRoot $source -TargetRoot $root -Branch main
        (Get-FileHash -LiteralPath $before.Path).Hash | Should -Be $before.Hash
        Should -Invoke git -Times 0
        Test-Path (Join-Path $root 'pipelines') | Should -BeFalse
    }

    It 'Configures only the declared workload entry points, leaving workload-owned templates unchanged' {
        Set-TestWorkloadContract -Root $root -WorkloadRoot workloads
        $contract = Get-M365DscWorkloadContract -RepositoryRoot $root
        Initialize-TestWorkload -Root $contract.Root
        $template = Join-Path $contract.Root 'pipelines\buildTemplate.yml'
        $before = (Get-FileHash -LiteralPath $template).Hash
        Set-M365DscPipelineConfiguration -RepositoryPath $root -EnvironmentName Dev,Test -PoolName PlatformPool -CredentialDelivery AzureDevOps
        (Get-FileHash -LiteralPath $template).Hash | Should -Be $before
        $yaml = Get-Content -LiteralPath (Join-Path $contract.Root 'pipelines\build.yml') -Raw | ConvertFrom-Yaml
        ($yaml.parameters | Where-Object name -EQ poolName).default | Should -Be PlatformPool
        $yaml.variables.M365DSC_CREDENTIAL_DELIVERY | Should -Be AzureDevOps
        $yaml.variables.M365DSC_WORKLOAD_CONTRACT_VERSION | Should -Be '1'
        Test-Path (Join-Path $root 'pipelines') | Should -BeFalse
    }

    It 'Transfers only workload configuration and never operator-local settings or paths' {
        Set-TestWorkloadContract -Root $root -WorkloadRoot workloads
        @{
            ProjectName = 'Workshop'
            OrganizationName = 'OperatorOrganization'
            LocalPath = 'C:\operator-only'
            SecretStorePath = '.local\Secrets\operator.kdbx'
            PersonalAccessToken = '<StoredInKdbx>'
            BuildAgents = @{ Password = '<StoredInKdbx>' }
        } | ConvertTo-Yaml | Set-Content -LiteralPath "$source\source\Global\ProjectSettings.yml"
        @{ Environments = @{ Dev = @{
            AzTenantName = 'synthetic.onmicrosoft.com'
            HasSharePointOnline = $false
            HasExchangeOnline = $false
            Identities = @(@{ Name = 'M365DscExportApplication' })
        } } } | ConvertTo-Yaml | Set-Content -LiteralPath "$source\source\Global\Azure.yml"

        Sync-PipelineRepositoryConfiguration -SourceRoot $source -TargetRoot $root
        $copied = Get-Content -LiteralPath "$root\workloads\source\Global\ProjectSettings.yml" -Raw | ConvertFrom-Yaml
        @($copied.Keys) | Should -Be @('ProjectName')
        $copied.ProjectName | Should -Be Workshop
        Test-Path "$root\source" | Should -BeFalse
        @(Get-ChildItem "$root\workloads\source\Global" -File) | Should -HaveCount 2
    }

    It 'Rejects plaintext credentials during bootstrap synchronization of a legacy workload' {
        @{ ProjectName = 'Workshop'; PersonalAccessToken = 'synthetic-plaintext' } |
            ConvertTo-Yaml | Set-Content -LiteralPath "$source\source\Global\ProjectSettings.yml"
        @{ Environments = @{ Dev = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; HasSharePointOnline = $false; HasExchangeOnline = $false
            Identities = @(@{ Name = 'M365DscExportApplication' })
        } } } | ConvertTo-Yaml | Set-Content -LiteralPath "$source\source\Global\Azure.yml"

        { Sync-PipelineRepositoryConfiguration -SourceRoot $source -TargetRoot $root } |
            Should -Throw '*credential placeholders*'

        Test-Path "$root\source" | Should -BeFalse
    }

    It 'Commits only contract configuration and entry points in a nested workload checkout' {
        Set-TestWorkloadContract -Root $root -WorkloadRoot workloads
        Initialize-TestWorkload -Root "$root\workloads"
        $origin = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).git"
        Invoke-TestWorkloadGit -Arguments @('init', '--bare', '--initial-branch=main', $origin) | Out-Null
        Invoke-TestWorkloadGit -Arguments @('init', '--initial-branch=main', $root) | Out-Null
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'config', 'user.email', 'fixture@example.com')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'config', 'user.name', 'Fixture')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'add', '--all')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'commit', '-m', 'Workload fixture') | Out-Null
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'remote', 'add', 'origin', $origin)
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'push', '-u', 'origin', 'main') | Out-Null
        $template = Join-Path $root 'workloads\pipelines\buildTemplate.yml'
        $templateHash = (Get-FileHash -LiteralPath $template).Hash
        $PipelineRepositoryPath = $root
        $PipelineBranch = 'main'
        $sourceRepositoryRoot = $source
        $secretBackend = 'Kdbx'
        $datum = @{ Global = @{ ProjectSettings = @{ AgentPoolName = 'ContractPool' } } }

        & $configureWorkload

        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'status', '--porcelain') | Should -BeNullOrEmpty
        $commit = Invoke-TestWorkloadGit -Arguments @('-C', $root, 'rev-parse', 'HEAD')
        Invoke-TestWorkloadGit -Arguments @("--git-dir=$origin", 'rev-parse', 'main') | Should -Be $commit
        (Get-FileHash -LiteralPath $template).Hash | Should -Be $templateHash
        $yaml = Get-Content -LiteralPath "$root\workloads\pipelines\build.yml" -Raw | ConvertFrom-Yaml
        ($yaml.parameters | Where-Object name -EQ poolName).default | Should -Be ContractPool
        Test-Path "$root\source" | Should -BeFalse
    }

    It 'Loads the provisioning publisher without any workload scripts or sibling workload checkout' {
        $publisherDirectory = Join-Path $root 'lab\Secrets\Kdbx'
        $azureDirectory = Join-Path $root 'lab\Azure'
        New-Item -ItemType Directory -Path $publisherDirectory, $azureDirectory -Force | Out-Null
        Copy-Item -LiteralPath "$PSScriptRoot\..\..\lab\Secrets\Kdbx\PipelinePublisher.psm1" -Destination $publisherDirectory
        Copy-Item -LiteralPath "$PSScriptRoot\..\..\lab\Azure\WorkloadContract.ps1" -Destination $azureDirectory
        $module = Import-Module (Join-Path $publisherDirectory 'PipelinePublisher.psm1') -Force -PassThru
        try
        {
            @($module.ExportedCommands.Keys) | Should -Contain Publish-M365DscKdbxPipelineSecrets
            @($module.ExportedCommands.Keys) | Should -Not -Contain Import-M365DscPipelineCertificate
            Test-Path (Join-Path $root 'pipelines') | Should -BeFalse
        }
        finally
        {
            Remove-Module -ModuleInfo $module
        }
    }

    It 'Publishes legacy patch hooks idempotently without replacing owner task scripts' {
        $repository = (Resolve-Path "$PSScriptRoot\..\..").Path
        $development = $source
        foreach ($path in @(
            Get-M365DscPipelineCredentialAssetPaths
            'pipelines\scripts\PatchMicrosoft365DscAADGroupsSettings.ps1'
            'pipelines\scripts\LegacyDscModuleTasks.ps1'
            'pipelines\scripts\Start-LocalDscConfiguration.ps1'
            '.build\PSResourceRetry.ps1'
        ))
        {
            $destination = Join-Path $development $path
            New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $repository $path) -Destination $destination
        }
        foreach ($path in Get-M365DscPipelineCredentialAssetPaths)
        {
            $destination = Join-Path $root $path
            New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $development $path) -Destination $destination
        }
        $ownerTasks = @'
task StartDscConfiguration {
    # owner setup remains
    try {
        Start-DscConfiguration -Path "$mofOutputDirectory\$environment" -Wait -Force -Verbose -ErrorAction Stop
    }
    catch {
        Start-DscConfiguration -Path "$mofOutputDirectory\$environment" -Wait -Force -Verbose -ErrorAction Stop
    }
}
task OwnerTask {}
'@
        $ownerTasks | Set-Content -LiteralPath "$root\.build\DscConfigurationTasks.ps1"
        @'
param()
Save-PSResource @savePowerShellGetParameters
Save-PSResource @savePSResourceParameters -ErrorVariable 'savePSResourceError'
if ($savePSResourceError)
{
    Write-Warning -Message 'Save-PSResource could not save (replace) one or more dependencies. This can be due to the module is loaded into the session (and referencing assemblies). Close the current session and open a new session and try again.'
}
'@ | Set-Content -LiteralPath "$root\Resolve-Dependency.ps1"
        $expectedTasks = ConvertTo-M365DscLocalDeploymentTasks -Content (Get-Content "$root\.build\DscConfigurationTasks.ps1" -Raw)
        'retired vault consumer' | Set-Content -LiteralPath "$root\pipelines\scripts\WorkloadKeyVault.psm1"
        $origin = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).git"
        Invoke-TestWorkloadGit -Arguments @('init', '--bare', '--initial-branch=main', $origin) | Out-Null
        Invoke-TestWorkloadGit -Arguments @('init', '--initial-branch=main', $root) | Out-Null
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'config', 'user.email', 'fixture@example.com')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'config', 'user.name', 'Fixture')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'add', '--all')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'commit', '-m', 'Legacy fixture') | Out-Null
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'remote', 'add', 'origin', $origin)
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'push', '-u', 'origin', 'main') | Out-Null

        $retiredPath = Join-Path $root 'pipelines\scripts\WorkloadKeyVault.psm1'
        'owner local edits' | Set-Content -LiteralPath $retiredPath
        { Sync-M365DscPipelineCredentialAssets -SourceRoot $development -TargetRoot $root -Branch main } |
            Should -Throw '*existing KDBX worker artifact edits*'
        Get-Content -LiteralPath $retiredPath -Raw | Should -Match 'owner local edits'
        'retired vault consumer' | Set-Content -LiteralPath $retiredPath
        Sync-M365DscPipelineCredentialAssets -SourceRoot $development -TargetRoot $root -Branch main
        $commit = Invoke-TestWorkloadGit -Arguments @('-C', $root, 'rev-parse', 'HEAD')
        @(Invoke-TestWorkloadGit -Arguments @('-C', $root, 'diff-tree', '--no-commit-id', '--name-only', '-r', 'HEAD')) |
            Should -Be @('.build/DscConfigurationTasks.ps1', '.build/LegacyDscModuleTasks.ps1', '.build/PSResourceRetry.ps1', 'Resolve-Dependency.ps1', 'pipelines/scripts/PatchMicrosoft365DscAADGroupsSettings.ps1', 'pipelines/scripts/Start-LocalDscConfiguration.ps1', 'pipelines/scripts/WorkloadKeyVault.psm1')
        Test-Path -LiteralPath "$root\pipelines\scripts\WorkloadKeyVault.psm1" | Should -BeFalse
        (Get-FileHash "$root\.build\LegacyDscModuleTasks.ps1").Hash |
            Should -Be (Get-FileHash "$development\pipelines\scripts\LegacyDscModuleTasks.ps1").Hash
        (Get-Content "$root\.build\DscConfigurationTasks.ps1" -Raw) | Should -BeExactly $expectedTasks
        Sync-M365DscPipelineCredentialAssets -SourceRoot $development -TargetRoot $root -Branch main
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'rev-parse', 'HEAD') | Should -Be $commit
        Invoke-TestWorkloadGit -Arguments @("--git-dir=$origin", 'rev-parse', 'main') | Should -Be $commit
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'status', '--porcelain') | Should -BeNullOrEmpty
    }

    Describe 'Legacy dependency resolver retry adaptation' {
        BeforeAll {
            $original = @'
param([string]$OwnerOption)
# owner behavior stays
Save-PSResource @savePowerShellGetParameters
Save-PSResource @savePSResourceParameters -ErrorVariable 'savePSResourceError'
if ($savePSResourceError)
{
    Write-Warning -Message 'Save-PSResource could not save (replace) one or more dependencies. This can be due to the module is loaded into the session (and referencing assemblies). Close the current session and open a new session and try again.'
}
Write-Output $OwnerOption
'@
        }
        It 'Preserves owner behavior, injects both wrappers, and is byte-idempotent for <Ending> files' -ForEach @(
            @{ Ending = 'LF'; Newline = "`n" }, @{ Ending = 'CRLF'; Newline = "`r`n" }
        ) {
            $inputText = $original.Replace("`r`n", "`n").Replace("`n", $Newline)
            $result = ConvertTo-M365DscRetryingDependencyResolver -Content $inputText
            $result | Should -Match '# owner behavior stays'
            $result | Should -Match 'Write-Output \$OwnerOption'
            $result | Should -Not -Match 'savePSResourceError'
            ([regex]::Matches($result, '-RetryCount 4 -RetryIntervalSeconds 30')).Count | Should -Be 2
            ([regex]::Matches($result, [regex]::Escape('.build\PSResourceRetry.ps1'))).Count | Should -Be 1
            $result.IndexOf('.build\PSResourceRetry.ps1') | Should -BeLessThan $result.IndexOf('Invoke-SavePSResourceWithRetry')
            (ConvertTo-M365DscRetryingDependencyResolver -Content $result) | Should -BeExactly $result
            if ($Ending -eq 'CRLF') { $result.Replace("`r`n", '') | Should -Not -Match "`n" }
        }
        It 'Refuses customized restore calls, warning handlers, and missing restore sites' -ForEach @(
            @{ Old = 'Save-PSResource @savePowerShellGetParameters'; New = 'Save-PSResource @savePowerShellGetParameters -Repository Custom' }
            @{ Old = 'Write-Warning -Message'; New = 'Write-Error -Message' }
            @{ Old = 'Save-PSResource @savePowerShellGetParameters'; New = '' }
        ) {
            { ConvertTo-M365DscRetryingDependencyResolver -Content $original.Replace($Old,$New) } | Should -Throw
        }
    }

    It 'Reads the selected Git revision contract rather than trusting a different working-copy manifest' {
        Set-TestWorkloadContract -Root $root -WorkloadRoot workloads
        Invoke-TestWorkloadGit -Arguments @('init', '--initial-branch=main', $root) | Out-Null
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'config', 'user.email', 'fixture@example.com')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'config', 'user.name', 'Fixture')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'add', '--all')
        Invoke-TestWorkloadGit -Arguments @('-C', $root, 'commit', '-m', 'Contract fixture') | Out-Null
        '{broken' | Set-Content -LiteralPath "$root\M365Dsc.Workload.json"

        (Get-M365DscWorkloadContract -RepositoryRoot $root -Revision HEAD).Prefix | Should -Be 'workloads/'
        { Get-M365DscWorkloadContract -RepositoryRoot $root } | Should -Throw
    }
}
