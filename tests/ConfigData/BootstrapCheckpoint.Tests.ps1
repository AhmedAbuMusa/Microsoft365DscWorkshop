BeforeAll {
    . "$PSScriptRoot\..\..\lab\InteractiveInput.ps1"
    . "$PSScriptRoot\..\..\lab\BootstrapCheckpointStore.ps1"
    . "$PSScriptRoot\..\..\lab\Azure\PipelineConfiguration.ps1"
    Import-Module "$PSScriptRoot\..\..\lab\BootstrapLogging.psm1" -Force
    $bootstrapPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Start Azure Lab.ps1'
    $tokens = $null
    $parseErrors = $null
    $bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $bootstrapPath,
        [ref]$tokens,
        [ref]$parseErrors
    )
    $parseErrors | Should -BeNullOrEmpty

    $checkpointFunctions = $bootstrapAst.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $_.Name -in @(
                'Write-BootstrapPhase',
                'Complete-BootstrapPhase',
                'Get-BootstrapPhaseNarrative',
                'Write-BootstrapStatus',
                'Test-SourceDependencyRestoreComplete',
                'Save-BootstrapCheckpoint',
                'Set-BootstrapStageState',
                'Update-BootstrapCheckpointSchema',
                'Invoke-BootstrapStage',
                'Update-BootstrapRepositoryCheckpoint',
                'Update-BootstrapPipelineBranchCheckpoint',
                'Update-BootstrapPipelineCredentialCheckpoint',
                'Get-BootstrapIdentityHash',
                'Get-RequiredConfigurationValue',
                'Sync-PipelineRepositoryConfiguration',
                'Update-BootstrapProjectRecoveryCheckpoint',
                'Invoke-LabScript',
                'Invoke-BootstrapChildScript'
            )
        }
    foreach ($functionAst in $checkpointFunctions)
    {
        . ([scriptblock]::Create($functionAst.Extent.Text))
    }
    $importStage = $bootstrapAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.CommandAst] -and
        $Node.GetCommandName() -eq 'Invoke-BootstrapStage' -and
        $Node.Extent.Text -match "-Index 4 -Name 'import-repository'"
    }, $true)
    $script:ImportStageAction = ($importStage.CommandElements |
        Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }).ScriptBlock.GetScriptBlock()
    $configurationStage = $bootstrapAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.CommandAst] -and
        $Node.GetCommandName() -eq 'Invoke-BootstrapStage' -and
        $Node.Extent.Text -match "-Index 7 -Name 'restore-target-dependencies'"
    }, $true)
    $script:ConfigurationStage = [scriptblock]::Create($configurationStage.Extent.Text)
    $agentStage = $bootstrapAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.CommandAst] -and
        $Node.GetCommandName() -eq 'Invoke-BootstrapStage' -and
        $Node.Extent.Text -match "-Index 13 -Name 'configure-agents'"
    }, $true)
    $agentAudit = $bootstrapAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.IfStatementAst] -and
        $Node.Extent.Text.StartsWith('if ($agentsAlreadyConfigured -and $verifyNativeExport)')
    }, $true)
    $agentIdentity = $bootstrapAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $Node.Left.Extent.Text -eq '$agentDeploymentId'
    }, $true)
    $agentIdentityGuard = $bootstrapAst.Find({
        param($Node)
        $Node -is [System.Management.Automation.Language.IfStatementAst] -and
        $Node.Extent.Text.StartsWith('if (-not $agentDeploymentId)')
    }, $true)
    $script:AgentStageAndAudit = [scriptblock]::Create(
        $agentIdentity.Extent.Text + "`n" + $agentIdentityGuard.Extent.Text + "`n" +
        $agentStage.Extent.Text + "`n" + $agentAudit.Extent.Text)
    $script:InitialPhaseActions = @{}
    $statements = $bootstrapAst.EndBlock.Statements
    for ($index = 0; $index -lt $statements.Count - 2; $index++)
    {
        if ($statements[$index] -isnot [System.Management.Automation.Language.PipelineAst]) { continue }
        $command = $statements[$index].PipelineElements[0]
        if ($command -isnot [System.Management.Automation.Language.CommandAst] -or
            $command.GetCommandName() -ne 'Write-BootstrapPhase') { continue }
        $phaseIndex = [int]$command.CommandElements[2].Value
        $script:InitialPhaseActions[$phaseIndex] = [scriptblock]::Create(
            ($statements[$index..($index + 2)] | ForEach-Object { $_.Extent.Text }) -join "`n"
        )
    }
}

Describe 'Bootstrap agent certificate verification' {
    BeforeAll {
        function Close-M365DscSecretStore {}
        function Set-GitAuthorizationHeader { param($AuthorizationHeader) }
        function Restore-GitAuthorizationHeader {}
    }
    BeforeEach {
        $repositoryRoot = $TestDrive
        $resolvedLocalPath = Join-Path $TestDrive 'workload'
        $script:targetEnvironmentNames = @('Test', 'Prod')
        $script:GitAuthorizationHeader = 'test'
        $script:ProtectedKdbxPassword = 'synthetic-protected-password'
        $script:LASTEXITCODE = 0
        $agentsAlreadyConfigured = $false
        $verifyNativeExport = $true
        $resumeIdentity = @{ SecretStoreIdentity = 'synthetic-kdbx-identity' }
        $script:BootstrapCheckpoint = @{ DeploymentId = 'different-checkpoint-hash' }
        Mock Write-Host {}
        Mock Close-M365DscSecretStore {}
        Mock Set-GitAuthorizationHeader {}
        Mock Restore-GitAuthorizationHeader {}
        Mock Invoke-BootstrapChildScript { $script:LASTEXITCODE = 0 }
        Mock Invoke-BootstrapStage {
            if (-not $agentsAlreadyConfigured) { & $Action }
        }
    }
    AfterEach { Remove-Variable -Name LASTEXITCODE -Scope Script -ErrorAction SilentlyContinue }
    It 'runs initial agent setup in a clean child with the existing database and native workload' {
        & $script:AgentStageAndAudit
        Should -Invoke Close-M365DscSecretStore -Times 1 -Exactly
        Should -Invoke Invoke-BootstrapChildScript -Times 1 -Exactly -ParameterFilter {
            $Arguments.ExistingStoreOnly -and $Arguments.ExpectedDeploymentId -eq $resumeIdentity.SecretStoreIdentity -and -not $Arguments.VerifyExportOnly -and
            $Arguments.ProtectedStorePassword -eq $script:ProtectedKdbxPassword -and
            $Arguments.WorkloadRepositoryPath -eq $resolvedLocalPath -and $Arguments.EnvironmentName.Count -eq 2
        }
        Should -Invoke Restore-GitAuthorizationHeader -Times 1 -Exactly
    }
    It 'checks certificates without repeating agent installation after a completed checkpoint' {
        $agentsAlreadyConfigured = $true
        & $script:AgentStageAndAudit
        Should -Invoke Close-M365DscSecretStore -Times 1 -Exactly
        Should -Invoke Invoke-BootstrapChildScript -Times 1 -Exactly -ParameterFilter {
            $Arguments.ExistingStoreOnly -and $Arguments.ExpectedDeploymentId -eq $resumeIdentity.SecretStoreIdentity -and $Arguments.VerifyExportOnly -and
            $Arguments.ProtectedStorePassword -eq $script:ProtectedKdbxPassword -and
            $Arguments.WorkloadRepositoryPath -eq $resolvedLocalPath
        }
        Should -Invoke Set-GitAuthorizationHeader -Times 0
    }
    It 'does not run native certificate audit for customized workloads' {
        $agentsAlreadyConfigured = $true
        $verifyNativeExport = $false
        & $script:AgentStageAndAudit
        Should -Invoke Invoke-BootstrapChildScript -Times 0
    }
    It 'propagates a failed agent child and restores Git authorization' {
        Mock Invoke-BootstrapChildScript { $script:LASTEXITCODE = 1 }
        { & $script:AgentStageAndAudit } | Should -Throw '*Agent setup failed with exit code 1*'
        Should -Invoke Restore-GitAuthorizationHeader -Times 1 -Exactly
    }
    It 'does not start the child if the original KDBX identity is missing' {
        $resumeIdentity.SecretStoreIdentity = ''
        { & $script:AgentStageAndAudit } | Should -Throw '*no KDBX deployment identity*'
        Should -Invoke Invoke-BootstrapChildScript -Times 0
    }
}

Describe 'Bootstrap project recovery state' {
    BeforeAll {
        Import-Module PowerShell-Yaml -ErrorAction Stop
    }
    BeforeEach {
        $script:OrganizationName = 'synthetic-org'
        $script:ProjectName = 'DSC'
        $script:RepositoryName = 'DSC'
        $script:ResolvedLocalPath = Join-Path $TestDrive 'old-clone'
        $script:repositoryRoot = $TestDrive
        $script:sourceSettingsPath = Join-Path $TestDrive 'ProjectSettings.yml'
        $script:BootstrapCheckpointPath = Join-Path $TestDrive 'old-checkpoint.json'
        $script:BootstrapCheckpointStoreDirectory = $TestDrive
        $script:BootstrapCheckpointLease = $null
        $script:BootstrapLegacyCheckpointPath = $null
        $script:BootstrapIdentityNames = @{}
        $script:BootstrapCheckpoint = @{
            SchemaVersion = 4; Fingerprint = 'old'; CurrentStage = $null
            CompletedStages = @('bootstrap-project-settings','configure-devops','create-vms','configure-agents')
        }
        Save-BootstrapCheckpoint
        $script:resumeIdentity = [ordered]@{
            OrganizationName = 'synthetic-org'; ProjectName = 'DSC'; RepositoryName = 'DSC'
            LocalPath = $resolvedLocalPath; DeploymentId = 'unchanged-deployment'
            SecretBackend = 'Kdbx'; SecretStoreIdentity = 'synthetic-store'
        }
        $script:RecoverySettings = @{
            OrganizationName = 'synthetic-org'; ProjectName = 'DSC42'; RepositoryName = 'DSC'
            LocalPath = (Join-Path $TestDrive 'new-clone')
        }
        $script:RecoverySettings | ConvertTo-Yaml | Set-Content $sourceSettingsPath
        Mock Write-Host {}
        Mock Invoke-LabScript {}
        Mock Invoke-BootstrapChildScript { $script:LASTEXITCODE = 0 }
    }
    AfterEach {
        if ($script:BootstrapCheckpointLease) { $script:BootstrapCheckpointLease.Dispose(); $script:BootstrapCheckpointLease = $null }
        $script:BootstrapCheckpointStoreDirectory = $null
        $script:BootstrapLegacyCheckpointPath = $null
    }

    It 'Refreshes the project and local path and preserves the previous checkpoint under a different identity' {
        Update-BootstrapProjectRecoveryCheckpoint -Settings $script:RecoverySettings -Identity $resumeIdentity | Should -BeTrue

        $script:ProjectName | Should -Be 'DSC42'
        $script:ResolvedLocalPath | Should -Be $script:RecoverySettings.LocalPath
        $resumeIdentity.ProjectName | Should -Be 'DSC42'
        $resumeIdentity.DeploymentId | Should -Be 'unchanged-deployment'
        $script:BootstrapCheckpoint.Fingerprint | Should -Be (Get-BootstrapIdentityHash -Identity $resumeIdentity)
        $script:BootstrapCheckpoint.CompletedStages | Should -BeNullOrEmpty
        $script:BootstrapCheckpoint.CurrentStage | Should -Be 'import-repository'
        Test-Path $script:BootstrapCheckpointPath | Should -BeTrue
        (Get-Content (Join-Path $TestDrive 'old-checkpoint.json') -Raw | ConvertFrom-Json).CompletedStages |
            Should -Contain 'configure-devops'
    }

    It 'Clears stale project setup completion even when recreating the same project name at a fresh path' {
        $script:RecoverySettings.ProjectName = 'DSC'
        Update-BootstrapProjectRecoveryCheckpoint -Settings $script:RecoverySettings -Identity $resumeIdentity | Should -BeTrue

        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'configure-devops'
        $script:BootstrapCheckpointPath | Should -Not -Be (Join-Path $TestDrive 'old-checkpoint.json')
    }

    It 'Keeps the checkpoint unchanged when import did not change the configuration' {
        $script:RecoverySettings.ProjectName = 'DSC'
        $script:RecoverySettings.LocalPath = $resolvedLocalPath
        Update-BootstrapProjectRecoveryCheckpoint -Settings $script:RecoverySettings -Identity $resumeIdentity | Should -BeFalse

        $script:BootstrapCheckpoint.Fingerprint | Should -Be 'old'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'configure-devops'
    }

    It 'Keeps the same deployment checkpoint and tenant/VM progress when only the clone path changes' {
        $script:RecoverySettings.ProjectName = 'DSC'
        $script:BootstrapCheckpoint.DeploymentId = Get-M365DscBootstrapDeploymentId -Identity $resumeIdentity
        $script:BootstrapCheckpoint.ConfigurationHashes = Get-M365DscBootstrapConfigurationHashes -Identity $resumeIdentity
        $script:BootstrapCheckpoint.CompletedStages += 'register-applications', 'test-connections'
        $originalPath = $script:BootstrapCheckpointPath

        Update-BootstrapProjectRecoveryCheckpoint -Settings $script:RecoverySettings -Identity $resumeIdentity | Should -BeTrue

        $script:BootstrapCheckpointPath | Should -Be $originalPath
        $script:BootstrapCheckpoint.DeploymentId | Should -Be (Get-M365DscBootstrapDeploymentId -Identity $resumeIdentity)
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'register-applications'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'create-vms'
        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'configure-devops'
        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'configure-agents'
    }

    It 'Continues the KDBX bootstrap with recovered YAML settings instead of the previous project and clone' {
        $SecretBackend = 'Kdbx'
        . $script:ImportStageAction

        $script:ProjectName | Should -Be 'DSC42'
        $script:ResolvedLocalPath | Should -Be $script:RecoverySettings.LocalPath
        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('bootstrap-project-settings')
        Should -Invoke Invoke-LabScript -Times 1 -Exactly
        Should -Invoke Invoke-BootstrapChildScript -Times 0
    }

}

Describe 'Bootstrap current deployment persistence' {
    BeforeEach {
        $script:repositoryRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $globalPath = Join-Path $script:repositoryRoot 'source\Global'
        $null = New-Item -ItemType Directory -Path $globalPath -Force
        Set-Content -LiteralPath (Join-Path $globalPath 'ProjectSettings.yml') -Value 'ProjectName: Example'
        Set-Content -LiteralPath (Join-Path $globalPath 'Azure.yml') -Value 'Environments: {}'
        $script:BootstrapCheckpointStoreDirectory = Join-Path $script:repositoryRoot 'checkpoints'
        $script:BootstrapCheckpointLease = $null
        $script:BootstrapLegacyCheckpointPath = $null
        $script:SecretBackend = 'Kdbx'
        $script:PersistenceIdentity = [ordered]@{
            SecretBackend = 'Kdbx'; SecretStoreIdentity = 'synthetic-store'
            OrganizationName = 'org'; ProjectName = 'project'; RepositoryName = 'repo'
            RepositoryRoot = $script:repositoryRoot; LocalPath = (Join-Path $TestDrive 'clone')
            BuildAgentVmSize = 'small'
        }
    }
    AfterEach {
        if ($script:BootstrapCheckpointLease) { $script:BootstrapCheckpointLease.Dispose(); $script:BootstrapCheckpointLease = $null }
        $script:BootstrapCheckpointStoreDirectory = $null
        $script:BootstrapLegacyCheckpointPath = $null
    }

    It 'Updates the same current file and binding while rechecking only changed worker stages' {
        $hash = Get-BootstrapIdentityHash -Identity $script:PersistenceIdentity
        $plan = Get-M365DscBootstrapCheckpointPlan -Identity $script:PersistenceIdentity -LegacyFingerprint $hash `
            -RepositoryRoot $script:repositoryRoot -CheckpointDirectory $script:BootstrapCheckpointStoreDirectory
        $script:BootstrapCheckpointLease = $plan.Lease
        $script:BootstrapCheckpointPath = $plan.Path
        $script:BootstrapCheckpoint = $plan.Checkpoint
        $null = Update-M365DscBootstrapCheckpointConfiguration -Checkpoint $script:BootstrapCheckpoint `
            -ConfigurationHashes (Get-M365DscBootstrapConfigurationHashes -Identity $script:PersistenceIdentity)
        $script:BootstrapCheckpoint.CompletedStages = @('register-applications', 'configure-devops', 'create-vms', 'configure-agents')
        Save-BootstrapCheckpoint
        $originalPath = $script:BootstrapCheckpointPath
        $script:BootstrapCheckpointLease.Dispose()
        $script:BootstrapCheckpointLease = $null

        $script:PersistenceIdentity.BuildAgentVmSize = 'large'
        $newHash = Get-BootstrapIdentityHash -Identity $script:PersistenceIdentity
        $plan = Get-M365DscBootstrapCheckpointPlan -Identity $script:PersistenceIdentity -LegacyFingerprint $newHash `
            -RepositoryRoot $script:repositoryRoot -CheckpointDirectory $script:BootstrapCheckpointStoreDirectory
        $script:BootstrapCheckpointLease = $plan.Lease
        $script:BootstrapCheckpointPath = $plan.Path
        $script:BootstrapCheckpoint = $plan.Checkpoint
        $null = Update-M365DscBootstrapCheckpointConfiguration -Checkpoint $script:BootstrapCheckpoint `
            -ConfigurationHashes (Get-M365DscBootstrapConfigurationHashes -Identity $script:PersistenceIdentity)
        $script:BootstrapCheckpoint.Fingerprint = $newHash
        Save-BootstrapCheckpoint

        $script:BootstrapCheckpointPath | Should -Be $originalPath
        $saved = Get-Content -LiteralPath $originalPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.CompletedStages | Should -Be @('register-applications', 'configure-devops')
        $binding = Get-M365DscBootstrapCheckpointBinding -RepositoryRoot $script:repositoryRoot -CheckpointDirectory $script:BootstrapCheckpointStoreDirectory
        $binding.Kind | Should -Be Active
        $binding.ContextMatches | Should -BeTrue
        $binding.CheckpointPath | Should -Be $originalPath
        @(Get-ChildItem -LiteralPath $script:BootstrapCheckpointStoreDirectory -Filter current.json -Recurse).Count | Should -Be 1
    }

    It 'Archives exact legacy progress only after the current checkpoint and active binding are saved' {
        $hash = Get-BootstrapIdentityHash -Identity $script:PersistenceIdentity
        $null = New-Item -ItemType Directory -Path $script:BootstrapCheckpointStoreDirectory -Force
        $legacyPath = Join-Path $script:BootstrapCheckpointStoreDirectory "$hash.json"
        @{ SchemaVersion = 4; Fingerprint = $hash; CompletedStages = @('register-applications'); CurrentStage = $null } |
            ConvertTo-Json | Set-Content -LiteralPath $legacyPath
        $plan = Get-M365DscBootstrapCheckpointPlan -Identity $script:PersistenceIdentity -LegacyFingerprint $hash `
            -RepositoryRoot $script:repositoryRoot -CheckpointDirectory $script:BootstrapCheckpointStoreDirectory
        $script:BootstrapCheckpointLease = $plan.Lease
        $script:BootstrapCheckpointPath = $plan.Path
        $script:BootstrapCheckpoint = $plan.Checkpoint
        $script:BootstrapLegacyCheckpointPath = $plan.LegacyPath

        Save-BootstrapCheckpoint

        Test-Path -LiteralPath $legacyPath | Should -BeFalse
        $archives = @(Get-ChildItem -LiteralPath (Join-Path $script:BootstrapCheckpointStoreDirectory 'archive\legacy') -Filter '*.json')
        $archives.Count | Should -Be 1
        (Get-Content -LiteralPath $archives[0].FullName -Raw | ConvertFrom-Json).CompletedStages | Should -Contain 'register-applications'
        (Get-M365DscBootstrapCheckpointBinding -RepositoryRoot $script:repositoryRoot -CheckpointDirectory $script:BootstrapCheckpointStoreDirectory).Kind |
            Should -Be Active
    }

    It 'Preserves the original legacy checkpoint if the active binding cannot be saved' {
        $hash = Get-BootstrapIdentityHash -Identity $script:PersistenceIdentity
        $null = New-Item -ItemType Directory -Path $script:BootstrapCheckpointStoreDirectory -Force
        $legacyPath = Join-Path $script:BootstrapCheckpointStoreDirectory "$hash.json"
        @{ SchemaVersion = 4; Fingerprint = $hash; CompletedStages = @('register-applications'); CurrentStage = $null } |
            ConvertTo-Json | Set-Content -LiteralPath $legacyPath
        $plan = Get-M365DscBootstrapCheckpointPlan -Identity $script:PersistenceIdentity -LegacyFingerprint $hash `
            -RepositoryRoot $script:repositoryRoot -CheckpointDirectory $script:BootstrapCheckpointStoreDirectory
        $script:BootstrapCheckpointLease = $plan.Lease
        $script:BootstrapCheckpointPath = $plan.Path
        $script:BootstrapCheckpoint = $plan.Checkpoint
        $script:BootstrapLegacyCheckpointPath = $plan.LegacyPath
        Mock Set-M365DscBootstrapCheckpointBinding { throw 'Synthetic binding failure' }

        { Save-BootstrapCheckpoint } | Should -Throw '*Synthetic binding failure*'

        Test-Path -LiteralPath $legacyPath | Should -BeTrue
        Test-Path -LiteralPath $script:BootstrapCheckpointPath | Should -BeTrue
    }
}

Describe 'Bootstrap checkpoint source context' {
    BeforeEach {
        $script:repositoryRoot = Join-Path $TestDrive 'source-context-repository'
        $globalPath = Join-Path $script:repositoryRoot 'source\Global'
        $null = New-Item -ItemType Directory -Path $globalPath -Force
        $script:ContextProjectPath = Join-Path $globalPath 'ProjectSettings.yml'
        $script:ContextAzurePath = Join-Path $globalPath 'Azure.yml'
        Set-Content -LiteralPath $script:ContextProjectPath -Value 'synthetic-project-config'
        Set-Content -LiteralPath $script:ContextAzurePath -Value 'synthetic-azure-config'
        $script:BootstrapCheckpointPath = Join-Path $TestDrive 'context-checkpoint.json'
        $script:BootstrapCheckpoint = @{
            SchemaVersion = 4; CompletedStages = @(); CurrentStage = 'legacy-stage'
        }
    }

    It 'Hashes source files afresh on every save and records only context metadata' {
        $SecretBackend = 'Kdbx'
        Save-BootstrapCheckpoint
        $first = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $first.StatusContext.RepositoryRoot | Should -Be ([IO.Path]::GetFullPath($repositoryRoot))
        $first.StatusContext.SecretBackend | Should -Be 'Kdbx'
        $first.StatusContext.ProjectSettingsHash | Should -Be (Get-FileHash $script:ContextProjectPath -Algorithm SHA256).Hash
        $first.StatusContext.AzureHash | Should -Be (Get-FileHash $script:ContextAzurePath -Algorithm SHA256).Hash

        Set-Content -LiteralPath $script:ContextProjectPath -Value 'recovered-project-config'
        Set-Content -LiteralPath $script:ContextAzurePath -Value 'edited-azure-config'
        Save-BootstrapCheckpoint
        $json = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw
        $second = $json | ConvertFrom-Json -AsHashtable
        $second.StatusContext.ProjectSettingsHash | Should -Not -Be $first.StatusContext.ProjectSettingsHash
        $second.StatusContext.AzureHash | Should -Not -Be $first.StatusContext.AzureHash
        $second.StatusContext.ProjectSettingsHash | Should -Be (Get-FileHash $script:ContextProjectPath -Algorithm SHA256).Hash
        $second.StatusContext.AzureHash | Should -Be (Get-FileHash $script:ContextAzurePath -Algorithm SHA256).Hash
        $json | Should -Not -Match 'recovered-project-config|edited-azure-config|synthetic-'
        $second.ContainsKey('StageStates') | Should -BeFalse
    }

    It 'Omits an unavailable backend under StrictMode without requiring YAML parsing' {
        Set-StrictMode -Version Latest
        Mock Get-Variable { $null } -ParameterFilter { $Name -eq 'SecretBackend' }
        Save-BootstrapCheckpoint
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.StatusContext.ContainsKey('SecretBackend') | Should -BeFalse
    }

    It 'Saves legacy checkpoints without context when <Missing> is unavailable' -ForEach @(
        @{ Missing = 'repositoryRoot' }
        @{ Missing = 'ProjectSettings.yml' }
        @{ Missing = 'Azure.yml' }
    ) {
        if ($Missing -eq 'repositoryRoot')
        {
            Mock Get-Variable { $null } -ParameterFilter { $Name -eq 'repositoryRoot' }
        }
        else { Remove-Item -LiteralPath (Join-Path $repositoryRoot "source\Global\$Missing") }
        Set-StrictMode -Version Latest
        Save-BootstrapCheckpoint
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.ContainsKey('StatusContext') | Should -BeFalse
        $saved.ContainsKey('StageStates') | Should -BeFalse
        $saved.CurrentStage | Should -Be 'legacy-stage'
    }
}

Describe 'Azure lab bootstrap checkpoint' {
    BeforeEach {
        $script:BootstrapPhaseCount = 13
        $script:BootstrapLogPath = Join-Path $TestDrive 'bootstrap.log'
        $script:BootstrapCheckpointPath = Join-Path -Path $TestDrive -ChildPath 'bootstrap-checkpoint.json'
        $script:BootstrapCheckpoint = @{
            SchemaVersion   = 4
            Fingerprint     = 'test'
            CompletedStages = @()
            CurrentStage    = $null
        }
        $script:StageActionCount = 0
        $script:PhaseMessages = [Collections.Generic.List[string]]::new()
        Mock Write-Host {
            param($Object)
            $script:PhaseMessages.Add([string]$Object)
        }
    }

    It 'Migrates old checkpoints and retries machine preparation once' {
        $checkpoint = '{"SchemaVersion":1,"Fingerprint":"test","CompletedStages":["import-repository","prepare-machine","verify-import"],"CurrentStage":"restore-target-dependencies"}' |
            ConvertFrom-Json -AsHashtable

        Update-BootstrapCheckpointSchema -Checkpoint $checkpoint | Should -BeTrue

        $checkpoint.SchemaVersion | Should -Be 4
        $checkpoint.CompletedStages | Should -Be @('import-repository')
        $checkpoint.CurrentStage | Should -Be 'restore-target-dependencies'
        Update-BootstrapCheckpointSchema -Checkpoint $checkpoint | Should -BeFalse
    }
    It 'Rechecks KDBX pipeline delivery when development artifacts change while retaining tenant and machine provisioning' {
        $script:BootstrapCheckpoint.PipelineCredentialAssetRevision = 'previous-worker-artifacts'
        $script:BootstrapCheckpoint.CompletedStages = @('configure-devops','register-applications','test-connections','create-vms','configure-agents')

        Update-BootstrapPipelineCredentialCheckpoint -Revision 'updated-worker-artifacts'

        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'configure-devops'
        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('register-applications','test-connections','create-vms','configure-agents')
        $script:BootstrapCheckpoint.CompletedStages += 'configure-devops'
        Update-BootstrapPipelineCredentialCheckpoint -Revision 'updated-worker-artifacts'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'configure-devops'
    }

    It 'Refreshes protected pipeline delivery when the selected database changes without resetting successful provisioning' {
        $storePath = Join-Path $TestDrive 'operator.kdbx'
        'synthetic-encrypted-store-v1' | Set-Content -LiteralPath $storePath
        Update-BootstrapPipelineCredentialCheckpoint -Revision 'unchanged-assets' -SecretStorePath $storePath
        $script:BootstrapCheckpoint.CompletedStages = @('configure-devops','register-applications','create-vms','configure-agents')
        $script:BootstrapCheckpoint.StageStates = @{ 'configure-devops' = @{ Status = 'Completed' } }
        Update-BootstrapPipelineCredentialCheckpoint -Revision 'unchanged-assets' -SecretStorePath $storePath
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'configure-devops'

        'synthetic-encrypted-store-v2' | Set-Content -LiteralPath $storePath
        Update-BootstrapPipelineCredentialCheckpoint -Revision 'unchanged-assets' -SecretStorePath $storePath

        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('register-applications','create-vms','configure-agents')
        $script:BootstrapCheckpoint.StageStates.ContainsKey('configure-devops') | Should -BeFalse
        $script:BootstrapCheckpoint.PipelineCredentialAssetRevision | Should -Match '^[a-f0-9]{64}$'
        (Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw) | Should -Not -Match 'synthetic-encrypted-store'
    }

    It 'Migrates workload checkout setup to provisioning in the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) without repeating tenant work' -ForEach @(
        @{ Schema = 2 }
        @{ Schema = 3 }
    ) {
        $checkpoint = @{
            SchemaVersion   = $Schema
            Fingerprint     = 'test'
            CompletedStages = @(
                'import-repository'
                'verify-import'
                'prepare-machine'
                'restore-target-dependencies'
                'initialize-target-build'
                'register-applications'
                'test-connections'
                'configure-devops'
            )
            CurrentStage    = 'create-vms'
        }

        Update-BootstrapCheckpointSchema -Checkpoint $checkpoint | Should -BeTrue

        $checkpoint.SchemaVersion | Should -Be 4
        $checkpoint.CompletedStages | Should -Be @(
            'import-repository'
            'register-applications'
            'test-connections'
        )
        $checkpoint.CurrentStage | Should -Be 'create-vms'
    }

    It 'Skips a stage after its completion was persisted' {
        $action = { $script:StageActionCount++ }

        Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action $action
        Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action $action

        $script:StageActionCount | Should -Be 1
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'test-stage'
        (Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json).CompletedStages |
            Should -Contain 'test-stage'
    }

    It 'Always synchronizes opted-in public configuration on resume and refreshes publication only for pending changes: <Pending>' -ForEach @(
        @{ Pending = $true }
        @{ Pending = $false }
    ) {
        $repositoryRoot = Join-Path $TestDrive 'source'
        $resolvedLocalPath = Join-Path $TestDrive 'workload'
        $script:GitCommand = @{ Source = 'git' }
        $script:BootstrapCheckpoint.CompletedStages = @('restore-target-dependencies', 'configure-devops', 'create-vms', 'configure-agents')
        $script:BootstrapCheckpoint.StageStates = @{ 'configure-devops' = @{ Status = 'Completed' } }
        Mock Test-M365DscWorkloadCustomization { $true }
        Mock Sync-M365DscPipelinePublicConfiguration {}
        Mock git {
            $global:LASTEXITCODE = 0
            if ($Pending) { ' M source/Global/Azure.yml' }
        }

        & $script:ConfigurationStage

        Should -Invoke Sync-M365DscPipelinePublicConfiguration -Times 1 -Exactly -ParameterFilter {
            $SourceRoot -eq $repositoryRoot -and $TargetRoot -eq $resolvedLocalPath
        }
        Should -Invoke git -Times 1 -Exactly
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'restore-target-dependencies'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'create-vms'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'configure-agents'
        ($script:BootstrapCheckpoint.CompletedStages -contains 'configure-devops') | Should -Be (-not $Pending)
        $script:BootstrapCheckpoint.StageStates.ContainsKey('configure-devops') | Should -Be (-not $Pending)
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json
        ($saved.CompletedStages -contains 'configure-devops') | Should -Be (-not $Pending)
    }

    It 'Stops a resumed configuration stage when pending changes cannot be inspected' {
        $repositoryRoot = Join-Path $TestDrive 'source'
        $resolvedLocalPath = Join-Path $TestDrive 'workload'
        $script:GitCommand = @{ Source = 'git' }
        $script:BootstrapCheckpoint.CompletedStages = @('restore-target-dependencies', 'create-vms')
        Mock Test-M365DscWorkloadCustomization { $true }
        Mock Sync-M365DscPipelinePublicConfiguration {}
        Mock git { $global:LASTEXITCODE = 1 }

        { & $script:ConfigurationStage } | Should -Throw '*Could not inspect synchronized workload configuration*'

        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'restore-target-dependencies'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'create-vms'
        $script:BootstrapCheckpoint.StageStates['restore-target-dependencies'].Status | Should -Be Failed
    }

    It 'Persists Running with UTC process identity before invoking the action' {
        Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action {
            $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
            $state = $saved.StageStates['test-stage']
            $state.Status | Should -Be 'Running'
            $state.ProcessId | Should -Be $PID
            $json = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw
            $json | Should -Match '"UpdatedAtUtc":\s*"\d{4}-\d{2}-\d{2}T[^"]+Z"'
            $json | Should -Match '"ProcessStartTimeUtc":\s*"\d{4}-\d{2}-\d{2}T[^"]+Z"'
            ([datetime]$state.ProcessStartTimeUtc) | Should -Be ([Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime())
            $saved.CompletedStages | Should -Not -Contain 'test-stage'
        }
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.StageStates['test-stage'].Status | Should -Be 'Completed'
        $saved.SchemaVersion | Should -Be 4
    }

    It 'Persists an explicit failure without exception contents or unrelated inferred failures' {
        $script:BootstrapCheckpoint.CurrentStage = 'legacy-interrupted-stage'
        { Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action {
                throw 'synthetic-sensitive-error-value'
            } } | Should -Throw 'synthetic-sensitive-error-value'

        $json = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw
        $saved = $json | ConvertFrom-Json -AsHashtable
        $saved.StageStates['test-stage'].Status | Should -Be 'Failed'
        $saved.StageStates.Keys | Should -Not -Contain 'legacy-interrupted-stage'
        $saved.StageStates['test-stage'].Keys | Sort-Object |
            Should -Be @('ProcessId', 'ProcessStartTimeUtc', 'Status', 'UpdatedAtUtc')
        $saved.CompletedStages | Should -Not -Contain 'test-stage'
        $saved.CurrentStage | Should -Be 'test-stage'
        $json | Should -Not -Match 'synthetic-sensitive-error-value'
    }

    It 'Clears only the attempted completion marker when the final save fails transiently' {
        $script:BootstrapCheckpoint.CompletedStages = @('import-repository', 'register-applications')
        $script:CheckpointSaveImplementation = ${function:Save-BootstrapCheckpoint}
        $script:CheckpointSaveCount = 0
        Mock Save-BootstrapCheckpoint {
            $script:CheckpointSaveCount++
            if ($script:CheckpointSaveCount -eq 2)
            {
                throw 'Synthetic final checkpoint save failure'
            }
            & $script:CheckpointSaveImplementation
        }

        { Invoke-BootstrapStage -Index 12 -Name 'create-vms' -Description 'Create VMs' -Action {
                $script:StageActionCount++
                $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
                $saved.StageStates['create-vms'].Status | Should -Be 'Running'
            } } | Should -Throw 'Synthetic final checkpoint save failure'

        $script:StageActionCount | Should -Be 1
        $script:CheckpointSaveCount | Should -Be 3
        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('import-repository', 'register-applications')
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.CompletedStages | Should -Be @('import-repository', 'register-applications')
        $saved.StageStates['create-vms'].Status | Should -Be 'Failed'
        $saved.CurrentStage | Should -Be 'create-vms'
    }

    It 'Warns if outcome persistence fails while preserving the original <Outcome> error' -ForEach @(
        @{ Outcome = 'Failed' }
        @{ Outcome = 'Cancelled' }
    ) {
        Mock Save-BootstrapCheckpoint {
            if ($script:BootstrapCheckpoint.StageStates['test-stage'].Status -ne 'Running')
            {
                throw 'Synthetic persistence failure'
            }
        }
        Mock Write-Warning {}
        $action = if ($Outcome -eq 'Cancelled')
        {
            { throw [OperationCanceledException]::new('Input cancelled: Original cancellation') }
        }
        else { { throw 'Original action failure' } }
        $caught = $null
        try { Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action $action }
        catch { $caught = $_ }

        $caught.Exception.Message | Should -Match 'Original '
        $script:BootstrapCheckpoint.StageStates['test-stage'].Status | Should -Be $Outcome
        (Test-M365DscInputCancellation -ErrorRecord $caught) | Should -Be ($Outcome -eq 'Cancelled')
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter {
            $Message -like '*Unable to persist*' -and $WarningAction -eq 'Continue'
        }
    }

    It 'Repeats only local setup when the GitHub revision changes, preserving all successful provisioning phases' {
        $script:BootstrapCheckpoint['RepositoryCommit'] = 'old-commit'
        $script:BootstrapCheckpoint.CompletedStages = @(
            'bootstrap-project-settings', 'import-repository', 'verify-import',
            'prepare-machine', 'restore-target-dependencies', 'initialize-target-build',
            'register-applications', 'test-connections', 'configure-devops', 'create-vms', 'configure-agents'
        )

        Update-BootstrapRepositoryCheckpoint -Commit 'new-commit'

        $script:BootstrapCheckpoint.CompletedStages | Should -Be @(
            'bootstrap-project-settings', 'import-repository', 'register-applications',
            'test-connections', 'configure-devops', 'create-vms', 'configure-agents'
        )
        (Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json).RepositoryCommit |
            Should -Be 'new-commit'
    }

    It 'Updates the repository checkpoint after the import stage returns (already completed: <AlreadyCompleted>)' -ForEach @(
        @{ AlreadyCompleted = $false }
        @{ AlreadyCompleted = $true }
    ) {
        if ($AlreadyCompleted)
        {
            $script:BootstrapCheckpoint.CompletedStages = @('import-repository')
        }

        Invoke-BootstrapStage -Index 4 -Name 'import-repository' -Description 'Synchronize repository' -Action {}
        Update-BootstrapRepositoryCheckpoint -Commit 'synchronized-commit'

        (Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json).RepositoryCommit |
            Should -Be 'synchronized-commit'
    }

    It 'Preserves completed downstream work when GitHub has not changed' {
        $script:BootstrapCheckpoint['RepositoryCommit'] = 'same-commit'
        $script:BootstrapCheckpoint.CompletedStages = @('import-repository', 'register-applications')

        Update-BootstrapRepositoryCheckpoint -Commit 'same-commit'

        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('import-repository', 'register-applications')
    }

    It 'Repeats only pipeline configuration when the selected branch changes' {
        $script:BootstrapCheckpoint.PipelineBranch = 'main'
        $script:BootstrapCheckpoint.CompletedStages = @(
            'verify-import', 'prepare-machine', 'initialize-target-build',
            'register-applications', 'test-connections', 'configure-devops', 'create-vms', 'configure-agents'
        )

        Update-BootstrapPipelineBranchCheckpoint -Branch 'feature/pipelines'

        $script:BootstrapCheckpoint.CompletedStages | Should -Be @(
            'prepare-machine', 'initialize-target-build',
            'register-applications', 'test-connections', 'create-vms', 'configure-agents'
        )
        (Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json).PipelineBranch |
            Should -Be 'feature/pipelines'
    }

    It 'Keeps pipeline provisioning completed when the selected branch is unchanged' {
        $script:BootstrapCheckpoint.PipelineBranch = 'feature/pipelines'
        $script:BootstrapCheckpoint.CompletedStages = @('configure-devops', 'create-vms')

        Update-BootstrapPipelineBranchCheckpoint -Branch 'feature/pipelines'

        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('configure-devops', 'create-vms')
    }

    It 'Revalidates local setup without forgetting successful provisioning when an older checkpoint has no revision' {
        $script:BootstrapCheckpoint.CompletedStages = @('import-repository', 'initialize-target-build', 'register-applications')

        Update-BootstrapRepositoryCheckpoint -Commit 'first-recorded-commit'

        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('import-repository', 'register-applications')
    }
    It 'Skips persisted successful phase <Index> (<Name>) after loading the saved checkpoint' -ForEach @(
        @{ Index = 3; Name = 'bootstrap-project-settings' }
        @{ Index = 4; Name = 'import-repository' }
        @{ Index = 5; Name = 'verify-import' }
        @{ Index = 6; Name = 'prepare-machine' }
        @{ Index = 7; Name = 'restore-target-dependencies' }
        @{ Index = 8; Name = 'initialize-target-build' }
        @{ Index = 9; Name = 'register-applications' }
        @{ Index = 10; Name = 'test-connections' }
        @{ Index = 11; Name = 'configure-devops' }
        @{ Index = 12; Name = 'create-vms' }
        @{ Index = 13; Name = 'configure-agents' }
    ) {
        Invoke-BootstrapStage -Index $Index -Name $Name -Description 'Successful stage' -Action { $script:StageActionCount++ }
        $script:BootstrapCheckpoint = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $script:PhaseMessages.Clear()
        Invoke-BootstrapStage -Index $Index -Name $Name -Description 'Successful stage' -Action { throw 'Completed action must not run again.' }
        $script:StageActionCount | Should -Be 1
        ($script:PhaseMessages -join "`n") | Should -Match 'Status: Skipped'
    }
    It 'Does not repeat application registration after an unrelated code update and a later phase failure' {
        $script:BootstrapCheckpoint.RepositoryCommit = 'old-commit'
        Invoke-BootstrapStage -Index 9 -Name 'register-applications' -Description 'Register applications' `
            -Action { $script:StageActionCount++ }
        { Invoke-BootstrapStage -Index 12 -Name 'create-vms' -Description 'Create VMs' `
                -Action { throw 'Synthetic VM provisioning failure' } } | Should -Throw '*VM provisioning failure*'
        $script:BootstrapCheckpoint = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        Update-BootstrapRepositoryCheckpoint -Commit 'new-commit'
        Invoke-BootstrapStage -Index 9 -Name 'register-applications' -Description 'Register applications' `
            -Action { throw 'Application registration must stay completed.' }
        Invoke-BootstrapStage -Index 12 -Name 'create-vms' -Description 'Create VMs' -Action { $script:StageActionCount++ }
        $script:StageActionCount | Should -Be 2
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'register-applications'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'create-vms'
    }
    It 'Retains the successful-run checkpoint rather than deleting it at completion' {
        $mainTry = $bootstrapAst.EndBlock.Statements | Where-Object {
            $_ -is [Management.Automation.Language.TryStatementAst] -and
            $_.Body.Extent.Text -like '*Azure lab bootstrap completed for*'
        }
        $completion = @($mainTry.Body.Statements | Where-Object {
            $_ -is [Management.Automation.Language.PipelineAst]
        })
        $finalization = [scriptblock]::Create(($completion | Select-Object -Last 4 | ForEach-Object { $_.Extent.Text }) -join "`n")
        $script:BootstrapCheckpoint.CompletedStages = @('register-applications', 'configure-agents')
        & $finalization
        Test-Path -LiteralPath $script:BootstrapCheckpointPath | Should -BeTrue
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.CompletedStages | Should -Be @('register-applications', 'configure-agents')
    }

    It 'Retries an interrupted stage and clears its current-stage marker after success' {
        { Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action { throw 'Simulated failure' } } |
            Should -Throw 'Simulated failure'

        $script:BootstrapCheckpoint.CurrentStage | Should -Be 'test-stage'
        $script:BootstrapCheckpoint = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $script:BootstrapCheckpoint.StageStates['test-stage'].Status | Should -Be 'Failed'

        Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action {
            $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
            $saved.StageStates['test-stage'].Status | Should -Be 'Running'
            $script:StageActionCount++
        }

        $script:StageActionCount | Should -Be 1
        $script:BootstrapCheckpoint.CurrentStage | Should -BeNullOrEmpty
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'test-stage'
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.StageStates['test-stage'].Status | Should -Be 'Completed'
    }

    It 'Reports timestamps and measured elapsed seconds for a successful phase <PhaseIndex>' -ForEach @(
        @{ PhaseIndex = 3 }
        @{ PhaseIndex = 13 }
    ) {
        Invoke-BootstrapStage -Index $PhaseIndex -Name 'timed-stage' -Description 'Timed stage' `
            -Action { [Threading.Thread]::Sleep(40) }

        $script:PhaseMessages | Where-Object { $_ -like 'Started:*' } |
            Should -Match '^Started: \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} [+-]\d{2}:\d{2}$'
        $completion = @($script:PhaseMessages | Where-Object { $_ -like '*finished:*' })
        $completion.Count | Should -Be 1
        $completion[0] | Should -Match ('^Phase {0:D2}/13 finished: .* \| Status: Completed \| Elapsed: [0-9.,]+s$' -f $PhaseIndex)
        $elapsedText = [regex]::Match($completion[0], 'Elapsed: ([0-9.,]+)s').Groups[1].Value
        [double]::Parse($elapsedText) | Should -BeGreaterOrEqual 0.040
        $script:BootstrapPhaseTimer.IsRunning | Should -BeFalse
    }

    It 'Finishes the timer on an action or checkpoint failure (<FailureAt>) without reporting success' -ForEach @(
        @{ FailureAt = 'Action' }
        @{ FailureAt = 'Checkpoint' }
    ) {
        if ($FailureAt -eq 'Checkpoint')
        {
            Mock Save-BootstrapCheckpoint { throw 'Simulated timer failure' }
        }
        { Invoke-BootstrapStage -Index 9 -Name 'timed-stage' -Description 'Timed stage' `
                -Action { throw 'Simulated timer failure' } } | Should -Throw 'Simulated timer failure'

        $script:PhaseMessages | Where-Object { $_ -like '*finished:*' } |
            Should -Match 'Phase 09/13 finished: .*Status: Failed.*Elapsed: [0-9.,]+s'
        @($script:PhaseMessages | Where-Object { $_ -like '*Status: Completed*' }).Count | Should -Be 0
        $script:BootstrapPhaseTimer.IsRunning | Should -BeFalse
        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'timed-stage'
    }

    It 'Reports a skipped phase without running its action' {
        $script:BootstrapCheckpoint.CompletedStages = @('timed-stage')

        Invoke-BootstrapStage -Index 9 -Name 'timed-stage' -Description 'Timed stage' `
            -Action { $script:StageActionCount++ }

        $script:StageActionCount | Should -Be 0
        @($script:PhaseMessages | Where-Object { $_ -like 'Started:*' }).Count | Should -Be 1
        $script:PhaseMessages | Where-Object { $_ -like '*finished:*' } |
            Should -Match 'Phase 09/13 finished: .*Status: Skipped.*Elapsed: [0-9.,]+s'
        $script:BootstrapPhaseTimer.IsRunning | Should -BeFalse
    }
    It 'Provides intended behavior and a closing result for every bootstrap phase' {
        foreach ($phaseIndex in 1..13)
        {
            $script:PhaseMessages.Clear()
            Write-BootstrapPhase -Index $phaseIndex -Description 'Phase description'
            Complete-BootstrapPhase -Status Completed
            @($script:PhaseMessages | Where-Object { $_ -match '^Intent: \S' }).Count | Should -Be 1
            @($script:PhaseMessages | Where-Object { $_ -match '^Result: \S' }).Count | Should -Be 1
        }
    }
    It 'Logs phase action details without losing checkpoint updates or the failure summary' {
        { Invoke-BootstrapStage -Index 11 -Name 'logged-stage' -Description 'Logged stage' -Action {
                Write-Information 'Synthetic detailed diagnostic' -InformationAction Continue
                throw 'Synthetic phase failure'
            } } | Should -Throw '*Synthetic phase failure*'
        $script:PhaseMessages | Should -Contain 'Intent: Configure Azure DevOps metadata; adapt workloads and publish pipeline credentials only when explicitly enabled.'
        ($script:PhaseMessages -join "`n") | Should -Match 'Result: Not completed: Synthetic phase failure'
        ($script:PhaseMessages -join "`n") | Should -Not -Match 'Synthetic detailed diagnostic'
        (Get-Content -LiteralPath $script:BootstrapLogPath -Raw) | Should -Match 'Synthetic detailed diagnostic'
        $script:BootstrapCheckpoint.CurrentStage | Should -Be 'logged-stage'
        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'logged-stage'
    }

    It 'Times phase 1 even when dependencies are already installed' {
        $repositoryRoot = $TestDrive
        $sourceRequiredModules = $TestDrive
        $ForceDependencyRestore = $false
        Mock Test-SourceDependencyRestoreComplete { $true }

        . ($script:InitialPhaseActions[1])

        $script:PhaseMessages | Where-Object { $_ -like '*finished:*' } |
            Should -Match 'Phase 01/13 finished: .*Status: Skipped.*Elapsed: [0-9.,]+s'
        $script:PhaseMessages | Should -Contain 'Skipping phase 01/13: all required dependency versions are already installed.'
        $script:BootstrapPhaseTimer.IsRunning | Should -BeFalse
    }
    It 'Marks operator cancellation as cancelled and leaves the interrupted stage resumable' {
        $script:BootstrapLogPath = Join-Path $TestDrive 'input-cancellation.log'
        $script:BootstrapCheckpoint.CompletedStages = @('import-repository')
        { Invoke-BootstrapStage -Index 9 -Name register-applications -Description 'Registration' -Action {
                throw [OperationCanceledException]::new('Input cancelled by the operator.')
            } } | Should -Throw '*Input cancelled*'
        $saved = Get-Content -LiteralPath $script:BootstrapCheckpointPath -Raw | ConvertFrom-Json -AsHashtable
        $saved.CompletedStages | Should -Be @('import-repository')
        $saved.CurrentStage | Should -Be 'register-applications'
        $saved.StageStates['register-applications'].Status | Should -Be 'Cancelled'
        ($script:PhaseMessages -join "`n") | Should -Match 'Status: Cancelled'
        ($script:PhaseMessages -join "`n") | Should -Not -Match 'Status: Failed'
        (Get-Content -LiteralPath $script:BootstrapLogPath -Raw) | Should -Not -Match '\[Error\]'
    }
    It 'Stops phase 2 cleanly on input cancellation rather than reporting a failure' {
        $repositoryRoot = $TestDrive
        Mock Import-Module { throw [OperationCanceledException]::new('Input cancelled by the operator.') }
        . ($script:InitialPhaseActions[2])
        ($script:PhaseMessages -join "`n") | Should -Match 'Phase 02/13 finished: .*Status: Cancelled'
        ($script:PhaseMessages -join "`n") | Should -Not -Match 'Status: Failed'
        $script:BootstrapPhaseTimer.IsRunning | Should -BeFalse
    }

    It 'Finishes initial phase <PhaseIndex> timers when dependency or configuration loading fails' -ForEach @(
        @{ PhaseIndex = 1 }
        @{ PhaseIndex = 2 }
    ) {
        $repositoryRoot = $TestDrive
        $sourceRequiredModules = $TestDrive
        $ForceDependencyRestore = $false
        Mock Test-SourceDependencyRestoreComplete { throw 'Initial phase failure' }
        Mock Import-Module { throw 'Initial phase failure' }

        { . ($script:InitialPhaseActions[$PhaseIndex]) } | Should -Throw 'Initial phase failure'

        $script:PhaseMessages | Where-Object { $_ -like '*finished:*' } |
            Should -Match ('Phase {0:D2}/13 finished: .*Status: Failed.*Elapsed: [0-9.,]+s' -f $PhaseIndex)
        $script:BootstrapPhaseTimer.IsRunning | Should -BeFalse
    }
}
