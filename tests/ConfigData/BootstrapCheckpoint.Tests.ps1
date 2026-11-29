BeforeAll {
    . "$PSScriptRoot\..\..\lab\InteractiveInput.ps1"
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
                'Update-BootstrapCheckpointSchema',
                'Invoke-BootstrapStage',
                'Update-BootstrapRepositoryCheckpoint',
                'Update-BootstrapPipelineBranchCheckpoint',
                'Update-BootstrapKdbxPipelineArtifactCheckpoint',
                'Get-BootstrapIdentityHash',
                'Get-RequiredConfigurationValue',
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
        $script:BootstrapCheckpoint = @{
            SchemaVersion = 4; Fingerprint = 'old'; CurrentStage = $null
            CompletedStages = @('bootstrap-project-settings','configure-devops','create-vms','configure-agents')
        }
        Save-BootstrapCheckpoint
        $script:resumeIdentity = [ordered]@{
            OrganizationName = 'synthetic-org'; ProjectName = 'DSC'; RepositoryName = 'DSC'
            LocalPath = $resolvedLocalPath; DeploymentId = 'unchanged-deployment'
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

    It 'Continues the KDBX bootstrap with recovered YAML settings instead of the previous project and clone' {
        $SecretBackend = 'Kdbx'
        . $script:ImportStageAction

        $script:ProjectName | Should -Be 'DSC42'
        $script:ResolvedLocalPath | Should -Be $script:RecoverySettings.LocalPath
        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('bootstrap-project-settings')
        Should -Invoke Invoke-LabScript -Times 1 -Exactly
        Should -Invoke Invoke-BootstrapChildScript -Times 0
    }

    It 'Initializes renamed Key Vault credentials after import without claiming completion if setup fails' {
        $SecretBackend = 'KeyVault'
        Mock Invoke-BootstrapChildScript {
            param($Path)
            if ($Path -like '*04 Setup Project Settings Key Vault.ps1') { $script:LASTEXITCODE = 2 }
            else { $script:LASTEXITCODE = 0 }
        }

        { . $script:ImportStageAction } | Should -Throw '*new project failed with exit code 2*'

        $script:BootstrapCheckpoint.CompletedStages | Should -BeNullOrEmpty
        Should -Invoke Invoke-BootstrapChildScript -Times 1 -Exactly -ParameterFilter { $Path -like '*04 Setup Project Settings Key Vault.ps1' }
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
        $script:BootstrapCheckpoint.KdbxPipelineArtifactRevision = 'previous-worker-artifacts'
        $script:BootstrapCheckpoint.CompletedStages = @('configure-devops','register-applications','test-connections','create-vms','configure-agents')

        Update-BootstrapKdbxPipelineArtifactCheckpoint -Revision 'updated-worker-artifacts'

        $script:BootstrapCheckpoint.CompletedStages | Should -Not -Contain 'configure-devops'
        $script:BootstrapCheckpoint.CompletedStages | Should -Be @('register-applications','test-connections','create-vms','configure-agents')
        $script:BootstrapCheckpoint.CompletedStages += 'configure-devops'
        Update-BootstrapKdbxPipelineArtifactCheckpoint -Revision 'updated-worker-artifacts'
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'configure-devops'
    }

    It 'Migrates imported-checkout setup to development-owned provisioning without repeating tenant work' -ForEach @(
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

        Invoke-BootstrapStage -Index 3 -Name 'test-stage' -Description 'Test stage' -Action { $script:StageActionCount++ }

        $script:StageActionCount | Should -Be 1
        $script:BootstrapCheckpoint.CurrentStage | Should -BeNullOrEmpty
        $script:BootstrapCheckpoint.CompletedStages | Should -Contain 'test-stage'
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
        $script:PhaseMessages | Should -Contain 'Intent: Configure Azure DevOps environments, agent pool, pipelines, and selected-backend secret delivery.'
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
