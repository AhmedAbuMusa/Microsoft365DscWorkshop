BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\lab\BootstrapCheckpointStore.ps1')
    Set-StrictMode -Version Latest

    function New-TestIdentity {
        return @{
            SecretBackend = 'KeyVault'
            SecretStoreIdentity = 'durable-store-1'
            OrganizationName = 'organization'
            ProjectName = 'project'
            RepositoryName = 'repository'
            CredentialVaultEnvironment = 'Test'
            Environments = @(
                @{ Name = 'Test'; TenantName = 'example.onmicrosoft.com'; Enabled = $true }
                @{ Name = 'Prod'; TenantName = 'production.onmicrosoft.com'; Enabled = $false }
            )
        }
    }

    function Write-TestJson {
        param([string] $Path, [System.Collections.IDictionary] $Data)
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
        [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Data -Depth 10))
    }

    function New-TestContext {
        param([string] $Root)
        $global = Join-Path $Root 'source\Global'
        [void][IO.Directory]::CreateDirectory($global)
        [IO.File]::WriteAllText((Join-Path $global 'ProjectSettings.yml'), 'ProjectName: project')
        [IO.File]::WriteAllText((Join-Path $global 'Azure.yml'), 'TenantName: example.onmicrosoft.com')
    }
}

Describe 'Bootstrap checkpoint store' {
    BeforeEach {
        $workspace = Join-Path (Join-Path $PSScriptRoot '..\..') ('.checkpoint-store-tests-' + [guid]::NewGuid().ToString('N'))
        $workspace = [IO.Path]::GetFullPath($workspace)
        [void][IO.Directory]::CreateDirectory($workspace)
        $root = Join-Path $workspace 'checkout'
        $store = Join-Path $workspace 'checkpoints'
        $fingerprint = 'a' * 64
        $otherFingerprint = 'b' * 64
        $identity = New-TestIdentity
        $plan = $null
    }

    AfterEach {
        if ($null -ne $plan) { $plan.Lease.Dispose() }
        Remove-Item -LiteralPath $workspace -Recurse -Force
    }

    It 'keeps one stable deployment across mutable settings and environment selection in the same tenant' {
        $id = Get-M365DscBootstrapDeploymentId $identity
        $identity.RepositoryRoot = 'C:\another-checkout'
        $identity.LocalPath = 'C:\new-path'
        $identity.GitHubRepositoryUrl = 'https://example.invalid/new-upstream'
        $identity.GitUserName = 'new user'
        $identity.GitUserEmail = 'new@example.invalid'
        $identity.AgentPoolName = 'new-pool'
        $identity.NumberOfBuildAgents = 7
        $identity.BuildAgentVmSize = 'larger'
        $identity.Environments[0].Name = 'Renamed'
        $identity.Environments[0].Enabled = $false
        $identity.Environments = @($identity.Environments[1], $identity.Environments[0])
        $identity.CredentialVaultEnvironment = 'Renamed'
        Get-M365DscBootstrapDeploymentId $identity | Should -BeExactly $id
    }

    It 'normalizes stable target whitespace and case' {
        $id = Get-M365DscBootstrapDeploymentId $identity
        $identity.OrganizationName = ' ORGANIZATION '
        $identity.ProjectName = ' PROJECT '
        $identity.SecretBackend = ' KEYVAULT '
        $identity.Environments[0].TenantName = ' EXAMPLE.ONMICROSOFT.COM '
        Get-M365DscBootstrapDeploymentId $identity | Should -BeExactly $id
    }

    It 'changes the deployment when <Field> changes' -ForEach @(
        @{ Field = 'SecretBackend' }
        @{ Field = 'SecretStoreIdentity' }
        @{ Field = 'OrganizationName' }
        @{ Field = 'ProjectName' }
        @{ Field = 'RepositoryName' }
    ) {
        $id = Get-M365DscBootstrapDeploymentId $identity
        $identity[$Field] = 'different'
        Get-M365DscBootstrapDeploymentId $identity | Should -Not -Be $id
    }

    It 'binds KeyVault to its credential tenant but not unrelated tenant changes' {
        $id = Get-M365DscBootstrapDeploymentId $identity
        $identity.Environments[1].TenantName = 'unrelated.example'
        Get-M365DscBootstrapDeploymentId $identity | Should -Be $id
        $identity.Environments[0].TenantName = 'different.example'
        Get-M365DscBootstrapDeploymentId $identity | Should -Not -Be $id
        $identity.CredentialVaultEnvironment = 'missing'
        { Get-M365DscBootstrapDeploymentId $identity } | Should -Throw '*exactly one tenant*'
    }

    It 'does not bind KeePass to environment selection' {
        $identity.SecretBackend = 'KeePass'
        $id = Get-M365DscBootstrapDeploymentId $identity
        $identity.CredentialVaultEnvironment = 'missing'
        $identity.Environments = @()
        Get-M365DscBootstrapDeploymentId $identity | Should -Be $id
    }

    It 'hashes missing optional configuration safely and dictionaries independently of key order' {
        $first = Get-M365DscBootstrapConfigurationHashes @{}
        $first.Keys -join ',' | Should -Be 'Source,Git,Credentials,Tenants,Pool,Workers'
        $one = @{ Environments = @(@{ Name = 'Test'; TenantName = 'example'; Flags = @{ B = 2; A = 1 } }) }
        $two = [ordered]@{ Environments = @([ordered]@{ Flags = [ordered]@{ A = 1; B = 2 }; TenantName = 'example'; Name = 'Test' }) }
        $hash1 = Get-M365DscBootstrapConfigurationHashes $one -IdentityNames @{ B = 'two'; A = 'one' }
        $hash2 = Get-M365DscBootstrapConfigurationHashes $two -IdentityNames ([ordered]@{ A = 'one'; B = 'two' })
        $hash1.Tenants | Should -BeExactly $hash2.Tenants
        $hash1.Values | ForEach-Object { $_ | Should -Match '^[a-f0-9]{64}$' }
        $hash3 = Get-M365DscBootstrapConfigurationHashes $one -IdentityNames @{ A = 'changed' }
        $hash3.Tenants | Should -Not -Be $hash1.Tenants
        $hash3.Source | Should -Be $hash1.Source
    }

    It 'invalidates only stages in the <Group> configuration group' -ForEach @(
        @{ Group = 'Source'; Expected = @('import-repository', 'verify-import', 'prepare-machine', 'restore-target-dependencies', 'initialize-target-build', 'configure-devops', 'configure-agents') }
        @{ Group = 'Git'; Expected = @('prepare-machine') }
        @{ Group = 'Credentials'; Expected = @('bootstrap-project-settings', 'register-applications', 'test-connections', 'configure-devops', 'create-vms', 'configure-agents') }
        @{ Group = 'Tenants'; Expected = @('register-applications', 'test-connections', 'configure-devops', 'create-vms', 'configure-agents') }
        @{ Group = 'Pool'; Expected = @('configure-devops', 'create-vms', 'configure-agents') }
        @{ Group = 'Workers'; Expected = @('create-vms', 'configure-agents') }
    ) {
        $hashes = Get-M365DscBootstrapConfigurationHashes $identity
        $previous = @{}
        foreach ($key in $hashes.Keys) { $previous[$key] = $hashes[$key] }
        $previous[$Group] = 'old'
        $checkpoint = @{
            ConfigurationHashes = $previous
            CompletedStages = @('unaffected-success') + $Expected
            CurrentStage = $Expected[0]
            StageStates = @{ 'unaffected-failure' = @{ Status = 'Failed' }; 'unaffected-success' = @{ Status = 'Completed' } }
        }
        foreach ($stage in $Expected) { $checkpoint.StageStates[$stage] = @{ Status = 'Failed' } }
        $invalid = @(Update-M365DscBootstrapCheckpointConfiguration $checkpoint $hashes)
        ($invalid | Sort-Object) -join ',' | Should -Be (($Expected | Sort-Object) -join ',')
        $checkpoint.CompletedStages -join ',' | Should -Be 'unaffected-success'
        $checkpoint.StageStates.Count | Should -Be 2
        $checkpoint.StageStates['unaffected-failure'].Status | Should -Be 'Failed'
        $checkpoint.StageStates['unaffected-success'].Status | Should -Be 'Completed'
        $checkpoint.CurrentStage | Should -BeNullOrEmpty
        @(Update-M365DscBootstrapCheckpointConfiguration $checkpoint $hashes).Count | Should -Be 0
    }

    It 'seeds unknown hashes without invalidation unless explicitly requested' {
        $checkpoint = @{ CompletedStages = @('custom-stage'); StageStates = @{ 'other-stage' = @{ Status = 'Failed' } }; CurrentStage = 'other-stage' }
        $hashes = Get-M365DscBootstrapConfigurationHashes $identity
        @(Update-M365DscBootstrapCheckpointConfiguration $checkpoint $hashes).Count | Should -Be 0
        $checkpoint.CompletedStages | Should -Be 'custom-stage'
        $checkpoint.Remove('ConfigurationHashes')
        $invalid = @(Update-M365DscBootstrapCheckpointConfiguration $checkpoint $hashes -InvalidateUnknown)
        $invalid | Should -Contain 'custom-stage'
        $invalid | Should -Contain 'other-stage'
        $checkpoint.CompletedStages.Count | Should -Be 0
        $checkpoint.StageStates.Count | Should -Be 0
        $checkpoint.CurrentStage | Should -BeNullOrEmpty
    }

    It 'retains an unaffected current stage and removes overlapping invalidations only once' {
        $hashes = Get-M365DscBootstrapConfigurationHashes $identity
        $checkpoint = @{ ConfigurationHashes = @{ Pool = 'old'; Workers = 'old' }; CurrentStage = 'register-applications' }
        $invalid = @(Update-M365DscBootstrapCheckpointConfiguration $checkpoint $hashes)
        $invalid.Count | Should -Be 3
        $checkpoint.CurrentStage | Should -Be 'register-applications'
    }

    It 'returns no context until both source files exist and hashes source bytes' {
        Get-M365DscBootstrapCheckpointContext $root | Should -BeNullOrEmpty
        New-TestContext $root
        $context = Get-M365DscBootstrapCheckpointContext "$root\." -SecretBackend 'KeePass'
        $context.RepositoryRoot | Should -BeExactly ([IO.Path]::GetFullPath($root).ToLowerInvariant())
        $context.SecretBackend | Should -Be 'KeePass'
        $context.AzureHash | Should -Match '^[a-f0-9]{64}$'
        [IO.File]::AppendAllText((Join-Path $root 'source\Global\Azure.yml'), 'changed')
        (Get-M365DscBootstrapCheckpointContext $root).AzureHash | Should -Not -Be $context.AzureHash
    }

    It 'isolates root bindings, derives safe paths and detects changed or unavailable context' {
        New-TestContext $root
        $id = Get-M365DscBootstrapDeploymentId $identity
        @(Set-M365DscBootstrapCheckpointBinding $root $store $id).Count | Should -Be 0
        $binding = Get-M365DscBootstrapCheckpointBinding "$root\." $store
        $binding.Kind | Should -Be 'Active'
        $binding.ContextMatches | Should -BeTrue
        $binding.CheckpointPath | Should -Be (Join-Path $store.ToLowerInvariant() "deployments\$id\current.json")
        Get-M365DscBootstrapCheckpointBinding (Join-Path $workspace 'another-root') $store | Should -BeNullOrEmpty
        [IO.File]::AppendAllText((Join-Path $root 'source\Global\ProjectSettings.yml'), 'changed')
        (Get-M365DscBootstrapCheckpointBinding $root $store).ContextMatches | Should -BeFalse
        @(Set-M365DscBootstrapCheckpointBinding $root $store $id).Count | Should -Be 0
        (Get-M365DscBootstrapCheckpointBinding $root $store).ContextMatches | Should -BeTrue
        Remove-Item (Join-Path $root 'source') -Recurse -Force
        (Get-M365DscBootstrapCheckpointBinding $root $store).ContextMatches | Should -BeFalse
    }

    It 'matches explicit context offline using normalized root and source hashes regardless of backend metadata' {
        New-TestContext $root
        $context = Get-M365DscBootstrapCheckpointContext $root -SecretBackend 'Kdbx'
        $context.RepositoryRoot = "$($root.ToUpperInvariant())\."
        $id = Get-M365DscBootstrapDeploymentId $identity
        Set-M365DscBootstrapCheckpointBinding $root $store $id -Context $context
        $binding = Get-M365DscBootstrapCheckpointBinding $root $store
        $binding.Data.Context.SecretBackend | Should -Be 'Kdbx'
        $binding.ContextMatches | Should -BeTrue
        (Get-M365DscBootstrapCheckpointContext $root).Contains('SecretBackend') | Should -BeFalse
        [IO.File]::AppendAllText((Join-Path $root 'source\Global\Azure.yml'), 'changed')
        (Get-M365DscBootstrapCheckpointBinding $root $store).ContextMatches | Should -BeFalse
    }

    It 'matches native uppercase file hashes with a mixed-case root containing an apostrophe' {
        $root = Join-Path $workspace "Operator's Checkout"
        New-TestContext $root
        $context = @{
            RepositoryRoot = $root
            ProjectSettingsHash = (Get-FileHash -LiteralPath (Join-Path $root 'source\Global\ProjectSettings.yml') -Algorithm SHA256).Hash
            AzureHash = (Get-FileHash -LiteralPath (Join-Path $root 'source\Global\Azure.yml') -Algorithm SHA256).Hash
            SecretBackend = 'Kdbx'
        }
        Set-M365DscBootstrapCheckpointBinding $root $store (Get-M365DscBootstrapDeploymentId $identity) -Context $context
        (Get-M365DscBootstrapCheckpointBinding $root $store).ContextMatches | Should -BeTrue
        [IO.File]::AppendAllText((Join-Path $root 'source\Global\ProjectSettings.yml'), 'changed')
        (Get-M365DscBootstrapCheckpointBinding $root $store).ContextMatches | Should -BeFalse
    }

    It 'rejects malformed, future, foreign-root and traversal bindings' {
        $id = Get-M365DscBootstrapDeploymentId $identity
        Set-M365DscBootstrapCheckpointBinding $root $store $id
        $path = (Get-ChildItem (Join-Path $store 'bindings') -File).FullName
        $badBindings = @(
            @{ SchemaVersion = 2; RepositoryRoot = $root.ToLowerInvariant(); DeploymentId = $id }
            @{ SchemaVersion = 1; RepositoryRoot = 'C:\foreign'; DeploymentId = $id }
            @{ SchemaVersion = 1; RepositoryRoot = $root.ToLowerInvariant(); DeploymentId = '..\outside' }
            @{ SchemaVersion = 1; RepositoryRoot = $root.ToLowerInvariant(); DeploymentId = $id; LegacyFingerprint = $fingerprint }
        )
        foreach ($bad in $badBindings) {
            Write-TestJson $path $bad
            { Get-M365DscBootstrapCheckpointBinding $root $store } | Should -Throw
        }
        [IO.File]::WriteAllText($path, '{broken')
        { Get-M365DscBootstrapCheckpointBinding $root $store } | Should -Throw '*Invalid checkpoint JSON*'
        { Set-M365DscBootstrapCheckpointBinding $root $store '..\outside' } | Should -Throw '*64 hexadecimal*'
    }

    It 'records an explicit legacy choice but cannot replace an active binding' {
        $old = Join-Path $store "$fingerprint.json"
        { Set-M365DscBootstrapLegacyBinding $root $store $fingerprint } | Should -Throw '*does not exist*'
        Write-TestJson $old @{ SchemaVersion = 3; Fingerprint = $fingerprint }
        @(Set-M365DscBootstrapLegacyBinding $root $store $fingerprint).Count | Should -Be 0
        $binding = Get-M365DscBootstrapCheckpointBinding $root $store
        $binding.Kind | Should -Be 'Legacy'
        $binding.CheckpointPath | Should -Be $old.ToLowerInvariant()
        $binding.ContextMatches | Should -BeFalse
        $binding.Data.Contains('DeploymentId') | Should -BeFalse
        Set-M365DscBootstrapCheckpointBinding $root $store (Get-M365DscBootstrapDeploymentId $identity)
        { Set-M365DscBootstrapLegacyBinding $root $store $fingerprint } | Should -Throw '*active deployment*'
    }

    It 'creates a new in-memory checkpoint without saving and holds an exclusive lease' {
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.Checkpoint.SchemaVersion | Should -Be 4
        $plan.Checkpoint.CompletedStages.Count | Should -Be 0
        $plan.Checkpoint.DeploymentId | Should -Be (Get-M365DscBootstrapDeploymentId $identity)
        Test-Path $plan.Path | Should -BeFalse
        Get-M365DscBootstrapCheckpointBinding $root $store | Should -BeNullOrEmpty
        { Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store } | Should -Throw '*lease*another bootstrap writer*'
        $plan.Lease.Dispose()
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.Lease.CanWrite | Should -BeTrue
    }

    It 'adopts only the exact old fingerprint in memory and preserves all old files' {
        $old = Join-Path $store "$fingerprint.json"
        $other = Join-Path $store "$otherFingerprint.json"
        Write-TestJson $old @{ SchemaVersion = 3; Fingerprint = $fingerprint; CompletedStages = @('create-vms') }
        Write-TestJson $other @{ SchemaVersion = 3; Fingerprint = $otherFingerprint }
        $oldText = [IO.File]::ReadAllText($old)
        Set-M365DscBootstrapLegacyBinding $root $store $otherFingerprint
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.LegacyPath | Should -Be $old.ToLowerInvariant()
        $plan.Checkpoint.CompletedStages | Should -Be 'create-vms'
        $plan.Checkpoint.DeploymentId | Should -Be $plan.DeploymentId
        [IO.File]::ReadAllText($old) | Should -BeExactly $oldText
        Test-Path $other | Should -BeTrue
        Test-Path $plan.Path | Should -BeFalse
    }

    It 'never guesses the latest checkpoint or adopts a different explicit legacy binding' {
        Write-TestJson (Join-Path $store "$otherFingerprint.json") @{ SchemaVersion = 3; Fingerprint = $otherFingerprint; CompletedStages = @('create-vms') }
        Set-M365DscBootstrapLegacyBinding $root $store $otherFingerprint
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.LegacyPath | Should -BeNullOrEmpty
        $plan.Checkpoint.CompletedStages.Count | Should -Be 0
    }

    It 'rejects a mismatched exact legacy file and releases the failed lease' {
        $old = Join-Path $store "$fingerprint.json"
        Write-TestJson $old @{ SchemaVersion = 3; Fingerprint = $otherFingerprint }
        { Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store } | Should -Throw '*exact expected fingerprint*'
        Write-TestJson $old @{ SchemaVersion = 3; Fingerprint = $fingerprint }
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.Lease.CanWrite | Should -BeTrue
    }

    It 'resumes canonical data before considering a legacy file' {
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.Checkpoint.CompletedStages = @('configure-devops')
        Write-TestJson $plan.Path $plan.Checkpoint
        $plan.Lease.Dispose()
        Write-TestJson (Join-Path $store "$fingerprint.json") @{ SchemaVersion = 3; Fingerprint = $fingerprint }
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.LegacyPath | Should -BeNullOrEmpty
        $plan.Checkpoint.CompletedStages | Should -Be 'configure-devops'
    }

    It 'rejects bad canonical data and releases its lease after each failure' {
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $path = $plan.Path
        $id = $plan.DeploymentId
        $plan.Lease.Dispose()
        foreach ($bad in @(
            @{ SchemaVersion = 5; DeploymentId = $id }
            @{ SchemaVersion = '4'; DeploymentId = $id }
            @{ SchemaVersion = 4; DeploymentId = $otherFingerprint }
            @{ DeploymentId = $id }
        )) {
            Write-TestJson $path $bad
            { Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store } | Should -Throw
        }
        [IO.File]::WriteAllText($path, '{broken')
        { Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store } | Should -Throw '*Invalid checkpoint JSON*'
        Write-TestJson $path @{ SchemaVersion = 4; DeploymentId = $id }
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.Lease.CanWrite | Should -BeTrue
    }

    It 'archives a copy on restart without modifying current or adopting legacy data' {
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        $plan.Checkpoint.CompletedStages = @('create-vms')
        Write-TestJson $plan.Path $plan.Checkpoint
        $original = [IO.File]::ReadAllText($plan.Path)
        $plan.Lease.Dispose()
        Write-TestJson (Join-Path $store "$fingerprint.json") @{ SchemaVersion = 3; Fingerprint = $fingerprint }
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store -Restart
        $plan.Checkpoint.CompletedStages.Count | Should -Be 0
        $plan.LegacyPath | Should -BeNullOrEmpty
        [IO.File]::ReadAllText($plan.Path) | Should -BeExactly $original
        $archives = @(Get-ChildItem (Join-Path ([IO.Path]::GetDirectoryName($plan.Path)) 'archive') -File)
        $archives.Count | Should -Be 1
        [IO.File]::ReadAllText($archives[0].FullName) | Should -BeExactly $original
        Test-Path (Join-Path $store "$fingerprint.json") | Should -BeTrue
    }

    It 'migrates only the intended legacy file after canonical data is saved' {
        $old = Join-Path $store "$fingerprint.json"
        $other = Join-Path $store "$otherFingerprint.json"
        Write-TestJson $old @{ SchemaVersion = 3; Fingerprint = $fingerprint }
        Write-TestJson $other @{ SchemaVersion = 3; Fingerprint = $otherFingerprint }
        $oldText = [IO.File]::ReadAllText($old)
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        { Complete-M365DscBootstrapCheckpointMigration $store $old $plan.Path } | Should -Throw
        Test-Path $old | Should -BeTrue
        [IO.File]::WriteAllText($plan.Path, '{broken')
        { Complete-M365DscBootstrapCheckpointMigration $store $old $plan.Path } | Should -Throw
        Test-Path $old | Should -BeTrue
        Write-TestJson $plan.Path $plan.Checkpoint
        @(Complete-M365DscBootstrapCheckpointMigration $store $old $plan.Path).Count | Should -Be 0
        Test-Path $old | Should -BeFalse
        Test-Path $other | Should -BeTrue
        Test-Path $plan.Path | Should -BeTrue
        $archived = @(Get-ChildItem (Join-Path $store 'archive\legacy') -File)
        $archived.Count | Should -Be 1
        $archived[0].Name | Should -Match "^$fingerprint-[a-f0-9]{32}\.json$"
        [IO.File]::ReadAllText($archived[0].FullName) | Should -BeExactly $oldText
        { Complete-M365DscBootstrapCheckpointMigration $store $old $plan.Path } | Should -Not -Throw
    }

    It 'rejects migration sources and destinations outside their confined paths' {
        $plan = Get-M365DscBootstrapCheckpointPlan $identity $fingerprint $root $store
        Write-TestJson $plan.Path $plan.Checkpoint
        $outside = Join-Path $workspace "$fingerprint.json"
        Write-TestJson $outside @{ SchemaVersion = 3; Fingerprint = $fingerprint }
        { Complete-M365DscBootstrapCheckpointMigration $store $outside $plan.Path } | Should -Throw '*direct child*'
        $old = Join-Path $store "$fingerprint.json"
        Write-TestJson $old @{ SchemaVersion = 3; Fingerprint = $fingerprint }
        { Complete-M365DscBootstrapCheckpointMigration $store $old $outside } | Should -Throw
        Test-Path $outside | Should -BeTrue
        Test-Path $old | Should -BeTrue
    }
}
