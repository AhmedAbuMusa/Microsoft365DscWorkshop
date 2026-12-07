BeforeAll {
    . "$PSScriptRoot\..\..\lab\InteractiveInput.ps1"
    . "$PSScriptRoot\..\..\lab\Azure\PipelineCredentials.ps1"
    . "$PSScriptRoot\..\..\lab\Azure\PipelineConfiguration.ps1"
    $bootstrapPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Start Azure Lab.ps1'
    $tokens = $null
    $parseErrors = $null
    $bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $bootstrapPath,
        [ref]$tokens,
        [ref]$parseErrors
    )
    $parseErrors | Should -BeNullOrEmpty

    $bootstrapFunctions = $bootstrapAst.FindAll({
            param($astNode)
            $astNode -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $astNode.Name -in @(
                'Set-GitAuthorizationHeader',
                'Restore-GitAuthorizationHeader',
                'Assert-FreshAzureSession',
                'Add-BicepInstallDirectoriesToPath',
                'Install-BicepCliFromRelease',
                'Test-SourceDependencyRestoreComplete',
                'Invoke-LabScript',
                'Invoke-LabScriptWithGitAuthorization',
                'Invoke-BootstrapChildScript',
                'Get-PipelineRepositoryIssues',
                'Sync-PipelineRepositoryConfiguration',
                'Get-ImportedAzureScriptIssues',
                'Confirm-AzureDevOpsCloneRefresh',
                'Update-OutdatedAzureDevOpsClone'
            )
        }, $true)
    foreach ($functionAst in $bootstrapFunctions)
    {
        . ([scriptblock]::Create($functionAst.Extent.Text))
    }

    $importAst = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Azure\05 Import GitHub Repository.ps1'),
        [ref]$tokens,
        [ref]$parseErrors
    )
    $parseErrors | Should -BeNullOrEmpty
    foreach ($functionAst in $importAst.FindAll({
                param($astNode)
                $astNode -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $astNode.Name -in @(
                    'Invoke-RepositoryGit', 'Get-GitHubRepositoryHead', 'Select-GitHubRepositoryBranch', 'Sync-GitHubRepository',
                    'Test-GitRemoteMatches', 'Assert-GitHubSourceCheckoutPath', 'Sync-GitHubSourceCheckout',
                    'Invoke-AzureDevOpsRestMethod', 'Get-AzureDevOpsHttpStatusCode', 'Wait-AzureDevOpsOperation',
                    'Get-AzureDevOpsProject', 'Ensure-AzureDevOpsProject', 'Ensure-AzureDevOpsRepository',
                    'Set-AzureDevOpsRecoveryConfiguration', 'Resolve-AzureDevOpsImportConflict'
                )
            }, $true))
    {
        . ([scriptblock]::Create($functionAst.Extent.Text))
    }

    $helperAst = [System.Management.Automation.Language.Parser]::ParseFile(
        (Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Azure\AzHelpers.psm1'),
        [ref]$tokens,
        [ref]$parseErrors
    )
    $parseErrors | Should -BeNullOrEmpty
    $contextFunction = $helperAst.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $_.Name -eq 'Write-M365DscEnvironmentContext'
    }
    . ([scriptblock]::Create($contextFunction.Extent.Text))
    foreach ($functionAst in $helperAst.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $_.Name -eq 'Initialize-M365DscResourceProvider'
        })
    {
        . ([scriptblock]::Create($functionAst.Extent.Text))
    }
}

Describe 'Azure DevOps import conflict recovery' {
    BeforeEach {
        $script:OrganizationName = 'synthetic-org'
        $script:ProjectName = 'DSC'
        $script:RepositoryName = 'DSC'
        $script:GitHubRepositoryUrl = 'https://github.com/example/current.git'
        $script:AuthorizationHeader = 'Basic synthetic'
        $script:repositoryRoot = Join-Path $TestDrive 'development'
        $script:ResolvedLocalPath = Join-Path $TestDrive 'old-checkout'
        $script:sourceSettingsPath = Join-Path $repositoryRoot 'ProjectSettings.yml'
        $null = New-Item $repositoryRoot -ItemType Directory -Force
        $null = New-Item $resolvedLocalPath -ItemType Directory -Force
        Set-Content (Join-Path $resolvedLocalPath 'preserved.txt') 'local work'
        $script:OriginalSettings = "ProjectName: DSC`r`nLocalPath: '$resolvedLocalPath'`r`nRepositoryName: DSC`r`nOther: keep # comment`r`n"
        [IO.File]::WriteAllText($sourceSettingsPath, $script:OriginalSettings)
        $script:Answers = [Collections.Generic.Queue[string]]::new()
        Mock Read-Host {
            if ($script:Answers.Count -eq 0) { throw 'Unexpected input prompt.' }
            $script:Answers.Dequeue()
        }
        Mock Write-Host {}
        Mock Write-Warning {}
        Mock Get-AzureDevOpsProject {
            param($Name)
            if (-not $Name -or $Name -eq 'DSC' -or $Name -eq 'Taken' -or $Name -eq 'DSC07')
            {
                [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111'; state = 'wellFormed' }
            }
        }
        Mock Wait-AzureDevOpsOperation {}
        Mock Start-Sleep { throw 'Unexpected import polling wait.' }
        Mock Invoke-AzureDevOpsRestMethod {
            param($Uri, $Method)
            if ($Method -eq 'Delete') { return @{ id = 'delete-operation' } }
            if ($Uri -like '*importRequests?*')
            {
                return @{ value = @(@{ status = 'completed'; parameters = @{ gitSource = @{ url = 'https://github.com/example/previous.git' } } }) }
            }
            @{ value = @(@{ id = 'repository-id'; name = 'DSC'; defaultBranch = 'refs/heads/main' }) }
        }
    }

    It 'Retries invalid and occupied replacement names, preserves the old clone, and saves only selected YAML settings' {
        foreach ($answer in @('1', 'bad/name', '1', 'Taken', '1', 'New Project', '')) { $script:Answers.Enqueue($answer) }

        Ensure-AzureDevOpsRepository | Should -BeFalse

        $script:ProjectName | Should -Be 'New Project'
        $script:ResolvedLocalPath | Should -Not -Be (Join-Path $TestDrive 'old-checkout')
        $saved = Get-Content $sourceSettingsPath -Raw
        $saved | Should -Match "ProjectName: 'New Project'"
        $saved | Should -Match ([regex]::Escape("LocalPath: '$resolvedLocalPath'"))
        $saved | Should -Match 'RepositoryName: DSC\r\nOther: keep # comment'
        Get-Content (Join-Path $TestDrive 'old-checkout\preserved.txt') | Should -Be 'local work'
        Test-Path $resolvedLocalPath | Should -BeFalse
        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 0 -ParameterFilter { $Method -in 'Post','Delete' }
    }

    It 'Appends exactly two digits and skips suffixes already occupied in the organization' {
        Mock Get-Random { 7; 8 }
        $script:Answers.Enqueue('2')
        $script:Answers.Enqueue('')

        Resolve-AzureDevOpsImportConflict -Reason 'Different source'

        $script:ProjectName | Should -Be 'DSC08'
        Should -Invoke Get-AzureDevOpsProject -Times 1 -Exactly -ParameterFilter { $Name -eq 'DSC07' }
        Should -Invoke Get-AzureDevOpsProject -Times 1 -Exactly -ParameterFilter { $Name -eq 'DSC08' }
        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 0 -ParameterFilter { $Method -eq 'Delete' }
    }

    It 'Returns to the recovery menu when all 100 suffixes are taken and cancels without changing configuration' {
        Mock Get-Random { 0..99 }
        Mock Get-AzureDevOpsProject { @{ id = 'occupied' } }
        $script:Answers.Enqueue('2')
        $script:Answers.Enqueue('4')

        { Resolve-AzureDevOpsImportConflict -Reason 'Different source' } | Should -Throw '*Input cancelled*'

        Should -Invoke Get-AzureDevOpsProject -Times 100 -Exactly
        Get-Content $sourceSettingsPath -Raw | Should -Be $script:OriginalSettings
        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 0
    }

    It 'Requires exact confirmation, deletes by the confirmed ID, waits, and allows project recreation' {
        foreach ($answer in @('3', 'delete synthetic-org/DSC', '1', 'DELETE synthetic-org/DSC', '')) { $script:Answers.Enqueue($answer) }

        Ensure-AzureDevOpsRepository | Should -BeFalse

        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Delete' -and $Uri -eq 'https://dev.azure.com/synthetic-org/_apis/projects/11111111-1111-1111-1111-111111111111?api-version=7.1'
        }
        Should -Invoke Wait-AzureDevOpsOperation -Times 1 -Exactly -ParameterFilter { $OperationId -eq 'delete-operation' }
        $script:ProjectName | Should -Be 'DSC'
        Get-Content (Join-Path $TestDrive 'old-checkout\preserved.txt') | Should -Be 'local work'

        Mock Get-AzureDevOpsProject {}
        Mock Invoke-AzureDevOpsRestMethod { @{ id = 'create-operation' } } -ParameterFilter { $Method -eq 'Post' }
        Ensure-AzureDevOpsProject
        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'Post' -and $Body.name -eq 'DSC' }
        Should -Invoke Wait-AzureDevOpsOperation -Times 1 -Exactly -ParameterFilter { $OperationId -eq 'create-operation' }
    }

    It 'Lets the runner decline deletion or cancel the menu without modifying any project or YAML' {
        foreach ($answer in @('3', '', '')) { $script:Answers.Enqueue($answer) }

        { Resolve-AzureDevOpsImportConflict -Reason 'Different source' } | Should -Throw '*Input cancelled*'

        Get-Content $sourceSettingsPath -Raw | Should -Be $script:OriginalSettings
        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 0
    }

    It 'Refuses to delete a project whose identity changed after confirmation' {
        $script:ProjectReads = 0
        Mock Get-AzureDevOpsProject {
            $script:ProjectReads++
            @{ id = if ($script:ProjectReads -eq 1) { '11111111-1111-1111-1111-111111111111' } else { '22222222-2222-2222-2222-222222222222' } }
        }
        foreach ($answer in @('3', 'DELETE synthetic-org/DSC', '')) { $script:Answers.Enqueue($answer) }

        { Resolve-AzureDevOpsImportConflict -Reason 'Different source' } | Should -Throw '*changed after confirmation*'

        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 0
    }

    It 'Does not create a replacement after a failed deletion operation' {
        Mock Wait-AzureDevOpsOperation { throw 'Deletion operation failed' }
        foreach ($answer in @('3', 'DELETE synthetic-org/DSC', '')) { $script:Answers.Enqueue($answer) }

        { Resolve-AzureDevOpsImportConflict -Reason 'Different source' } | Should -Throw 'Deletion operation failed'

        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 0 -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Rejects existing and development-local checkout paths before accepting an unused directory' {
        $newPath = Join-Path $TestDrive 'fresh $checkout'
        foreach ($answer in @((Join-Path $TestDrive 'old-checkout'), '1', 'inside-development', '1', $newPath)) { $script:Answers.Enqueue($answer) }

        Set-AzureDevOpsRecoveryConfiguration -ProjectName 'NewProject'

        $script:ResolvedLocalPath | Should -Be $newPath
        Get-Content $sourceSettingsPath -Raw | Should -Match ([regex]::Escape("LocalPath: '$newPath'"))
    }

    It 'Imports into the selected fresh project instead of starting another import in the conflicting repository' {
        foreach ($answer in @('1', 'NewProject', '')) { $script:Answers.Enqueue($answer) }
        Ensure-AzureDevOpsRepository | Should -BeFalse
        Mock Invoke-AzureDevOpsRestMethod {
            param($Uri, $Method)
            if ($Uri -like '*importRequests?api-version=*' -and $Method -eq 'Get') { return @{ value = @() } }
            if ($Uri -like '*importRequests?api-version=*' -and $Method -eq 'Post') { return @{ importRequestId = 42 } }
            if ($Uri -like '*importRequests/42?*') { return @{ status = 'completed' } }
            @{ value = @(@{ id = 'new-repository'; name = 'DSC' }) }
        }

        Ensure-AzureDevOpsRepository | Should -BeTrue

        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Post' -and $Uri -like 'https://dev.azure.com/synthetic-org/NewProject/*importRequests?*' -and
            $Body.parameters.gitSource.url -eq 'https://github.com/example/current.git'
        }
        Should -Invoke Invoke-AzureDevOpsRestMethod -Times 0 -ParameterFilter { $Method -eq 'Post' -and $Uri -like '*synthetic-org/DSC/*' }
    }

    It 'Reuses a matching completed import without a recovery prompt' {
        Mock Invoke-AzureDevOpsRestMethod {
            param($Uri)
            if ($Uri -like '*importRequests?*') {
                return @{ value = @(@{ status = 'completed'; parameters = @{ gitSource = @{ url = 'https://github.com/example/current.git' } } }) }
            }
            @{ value = @(@{ id = 'repository-id'; name = 'DSC' }) }
        }

        Ensure-AzureDevOpsRepository | Should -BeTrue

        Should -Invoke Read-Host -Times 0
    }
}


Describe 'Azure environment context output' {
    BeforeEach {
        Mock Write-Host {}
    }

    It 'Prints environment and tenant before sign-in without claiming undiscovered IDs' {
        $output = @(Write-M365DscEnvironmentContext -EnvironmentName 'Dev' -TenantName 'dev.example' -Operation 'Signing in')

        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq '[Environment: Dev] Signing in | Tenant: dev.example'
        }
        $output | Should -BeNullOrEmpty
    }

    It 'Includes discovered tenant and subscription details in terminal output' {
        Write-M365DscEnvironmentContext -EnvironmentName 'Test' -TenantName 'test.example' `
            -TenantId 'tenant-test' -SubscriptionId 'subscription-test' `
            -Operation 'Configuring applications'

        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq '[Environment: Test] Configuring applications | Tenant: test.example | Tenant ID: tenant-test | Subscription ID: subscription-test'
        }
    }

    It 'Uses the current environment details on each environment switch' {
        Write-M365DscEnvironmentContext -EnvironmentName 'Dev' -TenantName 'dev.example' `
            -TenantId 'tenant-dev' -SubscriptionId 'subscription-dev' -Operation 'Testing connections'
        Write-M365DscEnvironmentContext -EnvironmentName 'Prod' -TenantName 'prod.example' `
            -TenantId 'tenant-prod' -SubscriptionId 'subscription-prod' -Operation 'Testing connections'

        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq '[Environment: Dev] Testing connections | Tenant: dev.example | Tenant ID: tenant-dev | Subscription ID: subscription-dev'
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq '[Environment: Prod] Testing connections | Tenant: prod.example | Tenant ID: tenant-prod | Subscription ID: subscription-prod'
        }
    }
}

Describe 'Azure app registration environment selection' {
    BeforeAll {
        $tokens = $null
        $parseErrors = $null
        $registrationAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot '..\..\lab\Secrets\Kdbx\Register Applications.ps1'),
            [ref]$tokens,
            [ref]$parseErrors
        )
        $parseErrors | Should -BeNullOrEmpty
        $filterStatement = $registrationAst.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $_.Extent.Text -match 'An unknown environment was requested'
        }
        $registrationLoop = $registrationAst.EndBlock.Statements | Where-Object {
            $_ -is [System.Management.Automation.Language.ForEachStatementAst]
        }
        $authenticationStatement = $registrationLoop.Body.Statements | Where-Object {
            $_.Extent.Text -match '^\$context\s*=\s*Connect-M365DscEnvironmentContext'
        }
        # Exercise the real parameter/filter/loop code through the first context message, without signing in.
        $loopPrefix = $registrationLoop.Extent.Text.Substring(
            0, $authenticationStatement.Extent.StartOffset - $registrationLoop.Extent.StartOffset
        )
        $registrationContextScript = [scriptblock]::Create(
            $registrationAst.ParamBlock.Extent.Text + "`n" + $filterStatement.Extent.Text + "`n" + $loopPrefix + "`n}"
        )
    }

    It 'Prints scalar environment names with filter <Filter>' -ForEach @(
        @{ Filter = @('Dev', 'Test'); ExpectedCount = 2 }
        @{ Filter = $null; ExpectedCount = 3 }
    ) {
        $datum = [pscustomobject]@{
            Global = [pscustomobject]@{
                Azure = [pscustomobject]@{
                    Environments = [ordered]@{
                        Dev = [pscustomobject]@{ AzTenantName = 'dev.example' }
                        Test = [pscustomobject]@{ AzTenantName = 'test.example' }
                        Prod = [pscustomobject]@{ AzTenantName = 'prod.example' }
                    }
                }
            }
        }
        $names = @($datum.Global.Azure.Environments.Keys)
        Mock Write-Host {}
        $arguments = @{}
        if ($Filter)
        {
            $arguments.EnvironmentName = $Filter
        }

        & $registrationContextScript @arguments

        Should -Invoke Write-Host -Times $ExpectedCount -Exactly
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq "Registering isolated KDBX deployment applications for 'Dev'."
        }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
            $Object -eq "Registering isolated KDBX deployment applications for 'Test'."
        }
    }
}

Describe 'GitHub to Azure DevOps synchronization' {
    BeforeAll {
        Import-Module powershell-yaml -ErrorAction Stop
    }
    BeforeEach {
        $script:GitCommand = Get-Command git
        $syncRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $githubPath = Join-Path $syncRoot 'github.git'
        $devopsPath = Join-Path $syncRoot 'devops.git'
        $seedPath = Join-Path $syncRoot 'seed'
        $checkoutPath = Join-Path $syncRoot 'checkout'
        New-Item -ItemType Directory -Path $syncRoot | Out-Null
        Invoke-RepositoryGit -Arguments @('init', '--bare', '--initial-branch=main', $githubPath) | Out-Null
        Invoke-RepositoryGit -Arguments @('init', '--bare', '--initial-branch=main', $devopsPath) | Out-Null
        Invoke-RepositoryGit -Arguments @('init', '--initial-branch=main', $seedPath) | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'config', 'user.name', 'Sync test') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'config', 'user.email', 'sync@example.invalid') | Out-Null
        $configDirectory = Join-Path $seedPath 'source\Global'
        New-Item -ItemType Directory -Path $configDirectory -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $configDirectory 'ProjectSettings.yml') -Value 'remote-project'
        Set-Content -LiteralPath (Join-Path $configDirectory 'Azure.yml') -Value 'remote-azure'
        Set-Content -LiteralPath (Join-Path $seedPath 'README.md') -Value 'version-one'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'Initial') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $devopsPath, 'main') | Out-Null
        Invoke-RepositoryGit -Arguments @('clone', $devopsPath, $checkoutPath) | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'config', 'user.name', 'Sync test') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'config', 'user.email', 'sync@example.invalid') | Out-Null
        $initialCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')
        Set-Content -LiteralPath (Join-Path $seedPath 'README.md') -Value 'version-two'
        Set-Content -LiteralPath (Join-Path $configDirectory 'Azure.yml') -Value 'updated-remote-azure'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'GitHub update') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        $sourceCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')
    }

    It 'Keeps upstream code aligned while preserving configuration for value filling' {
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch main -ConfigurationOnly
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch main -ConfigurationOnly
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $sourceCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $sourceCommit
        Get-Content "$checkoutPath\source\Global\Azure.yml" | Should -Be 'remote-azure'
        Get-Content "$checkoutPath\README.md" | Should -Be 'version-two'
        Assert-M365DscWorkloadCodeUnmodified -RepositoryRoot $checkoutPath
    }

    It 'Allows configuration-only commits while integrating later upstream code updates' {
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch main -ConfigurationOnly
        'configured-project' | Set-Content "$checkoutPath\source\Global\ProjectSettings.yml"
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'add', 'source/Global/ProjectSettings.yml') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-m', 'Public configuration',
            '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        'version-three' | Set-Content "$seedPath\README.md"
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-am', 'Upstream code update',
            '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch main -ConfigurationOnly

        Get-Content "$checkoutPath\README.md" | Should -Be 'version-three'
        Get-Content "$checkoutPath\source\Global\ProjectSettings.yml" | Should -Be 'configured-project'
        Assert-M365DscWorkloadCodeUnmodified -RepositoryRoot $checkoutPath
    }

    It 'Refuses to publish <LocalChange> with customization disabled and preserves the existing work' -ForEach @(
        @{ LocalChange = 'untracked files' }
        @{ LocalChange = 'previous orchestrator commits' }
    ) {
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch main -ConfigurationOnly
        $path = if ($LocalChange -eq 'configuration edits') {
            "$checkoutPath\source\Global\ProjectSettings.yml"
        } else { "$checkoutPath\operator-change.txt" }
        'preserved local work' | Set-Content $path
        if ($LocalChange -eq 'previous orchestrator commits')
        {
            Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'add', '--all') | Out-Null
            Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-m', 'Previous operator change',
                '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        }
        { Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch main -ConfigurationOnly } |
            Should -Throw '*Configuration-only publication permits*'
        Get-Content $path | Should -Be 'preserved local work'
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $sourceCommit
    }

    It 'Always fills GitHub checkout public values without publishing secrets or code changes' {
        $operatorPath = Join-Path $syncRoot 'operator'
        $githubCheckout = Join-Path $syncRoot 'github-checkout'
        New-Item -ItemType Directory -Path "$operatorPath\source\Global" -Force | Out-Null
        "ProjectName: OperatorOnly`nCustomizeWorkload: false" | Set-Content "$operatorPath\source\Global\ProjectSettings.yml"
        $operatorAzure = @{ Environments = @{ Dev = @{
            AzTenantName = 'operator.onmicrosoft.com'; HasSharePointOnline = $false; HasExchangeOnline = $false
            Identities = @(@{ Name = 'M365DscExportApplication' })
        } } } | ConvertTo-Yaml
        $operatorAzure | Set-Content "$operatorPath\source\Global\Azure.yml"
        'ProjectName: <ProjectName>' | Set-Content "$seedPath\source\Global\ProjectSettings.yml"
        $template = $operatorAzure.Replace('operator.onmicrosoft.com', '<TenantName>') + "`n"
        $template = $template.Replace('    AzTenantName:', '    AzTenantId: <TenantId>' + "`n    AzTenantName:")
        $template | Set-Content "$seedPath\source\Global\Azure.yml"
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'Original workload templates',
            '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        $sourceCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')
        Mock Get-M365DscPipelineEnvironmentMetadata {
            @{ AzTenantId = '11111111-2222-3333-4444-555555555555' }
        }
        Sync-GitHubSourceCheckout -Path $githubCheckout -SourceRoot $operatorPath `
            -PipelineRepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch main
        Invoke-RepositoryGit -Arguments @('-C', $githubCheckout, 'rev-parse', 'HEAD') | Should -Be $sourceCommit
        Get-Content "$githubCheckout\source\Global\ProjectSettings.yml" | Should -Be 'ProjectName: OperatorOnly'
        $filled = Get-Content "$githubCheckout\source\Global\Azure.yml" -Raw | ConvertFrom-Yaml
        $filled.Environments.Dev.AzTenantId | Should -Be '11111111-2222-3333-4444-555555555555'
        $filled.Environments.Dev.AzTenantName | Should -Be 'operator.onmicrosoft.com'
        @(Invoke-RepositoryGit -Arguments @('-C', $githubCheckout, 'diff', '--name-only')) |
            Should -Be @('source/Global/Azure.yml','source/Global/ProjectSettings.yml')
        Should -Invoke Get-M365DscPipelineEnvironmentMetadata -Times 1 -Exactly
    }

    It 'Clones and refreshes the separate GitHub checkout with current public settings without publishing them: <WorkloadRoot>' -ForEach @(
        @{ WorkloadRoot = '.' }, @{ WorkloadRoot = 'workload' }
    ) {
        $operatorPath = Join-Path $syncRoot 'operator'
        $githubCheckout = Join-Path $syncRoot 'github-checkout'
        $configurationPrefix = if ($WorkloadRoot -eq '.') { 'source/Global' } else { "$WorkloadRoot/source/Global" }
        $configurationDirectory = $configurationPrefix.Replace('/', '\')
        'ProjectName: remote-project' | Set-Content "$seedPath\source\Global\ProjectSettings.yml"
        @'
Environments:
  Dev:
    AzTenantName: remote.onmicrosoft.com
    HasSharePointOnline: false
    HasExchangeOnline: false
    Identities:
    - Name: CurrentIdentity
'@ | Set-Content "$seedPath\source\Global\Azure.yml"
        if ($WorkloadRoot -ne '.')
        {
            New-Item -ItemType Directory -Path (Join-Path $seedPath $configurationDirectory) -Force | Out-Null
            @{ contractVersion = 1; workloadRoot = $WorkloadRoot; credentialDelivery = @('AzureDevOps') } |
                ConvertTo-Json | Set-Content -LiteralPath "$seedPath\M365Dsc.Workload.json"
            Copy-Item -LiteralPath "$seedPath\source\Global\ProjectSettings.yml", "$seedPath\source\Global\Azure.yml" `
                -Destination (Join-Path $seedPath $configurationDirectory)
        }
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'Original workload templates',
            '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        $sourceCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')
        New-Item -ItemType Directory -Path "$operatorPath\source\Global", "$operatorPath\.local" -Force | Out-Null
        'synthetic-encrypted-store' | Set-Content -LiteralPath "$operatorPath\.local\operator.kdbx"
        @{ ProjectName = 'CurrentProject'; CustomizeWorkload = $true; GithubLocalPath = $githubCheckout; LocalPath = $checkoutPath } | ConvertTo-Yaml |
            Set-Content -LiteralPath "$operatorPath\source\Global\ProjectSettings.yml"
        @{ Environments = @{ Dev = @{
            AzTenantName = 'current.onmicrosoft.com'
            HasSharePointOnline = $false
            HasExchangeOnline = $false
            Identities = @(@{ Name = 'CurrentIdentity' })
        } } } | ConvertTo-Yaml | Set-Content -LiteralPath "$operatorPath\source\Global\Azure.yml"
        $arguments = @{
            Path = $githubCheckout; SourceRoot = $operatorPath
            PipelineRepositoryPath = $checkoutPath; RepositoryUrl = $githubPath; Branch = 'main'
        }

        Sync-GitHubSourceCheckout @arguments

        Invoke-RepositoryGit -Arguments @('-C', $githubCheckout, 'remote', 'get-url', 'origin') | Should -Be $githubPath
        Invoke-RepositoryGit -Arguments @('-C', $githubCheckout, 'rev-parse', 'HEAD') | Should -Be $sourceCommit
        $copiedSettings = Get-Content "$githubCheckout\$configurationDirectory\ProjectSettings.yml" -Raw | ConvertFrom-Yaml
        $copiedSettings.ProjectName | Should -Be 'CurrentProject'
        @($copiedSettings.Keys) | Should -Be @('ProjectName')
        (Get-Content "$githubCheckout\$configurationDirectory\Azure.yml" -Raw | ConvertFrom-Yaml).Environments.Dev.AzTenantName | Should -Be 'current.onmicrosoft.com'
        @(Get-ChildItem $githubCheckout -Recurse -Filter '*.kdbx' -File).Count | Should -Be 0
        @(Invoke-RepositoryGit -Arguments @('-C', $githubCheckout, 'diff', '--cached', '--name-only')).Count | Should -Be 0
        @(Invoke-RepositoryGit -Arguments @('-C', $githubCheckout, 'diff', '--name-only')) |
            Should -Be @("$configurationPrefix/Azure.yml", "$configurationPrefix/ProjectSettings.yml")

        Set-Content -LiteralPath (Join-Path $seedPath 'README.md') -Value 'version-three'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-am', 'Another source update',
            '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        $latestCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')
        @{ ProjectName = 'UpdatedProject'; CustomizeWorkload = $true } | ConvertTo-Yaml |
            Set-Content -LiteralPath "$operatorPath\source\Global\ProjectSettings.yml"

        Sync-GitHubSourceCheckout @arguments
        Sync-GitHubSourceCheckout @arguments

        Get-Content "$githubCheckout\README.md" | Should -Be 'version-three'
        (Get-Content "$githubCheckout\$configurationDirectory\ProjectSettings.yml" -Raw | ConvertFrom-Yaml).ProjectName | Should -Be 'UpdatedProject'
        Invoke-RepositoryGit -Arguments @('-C', $githubCheckout, 'rev-parse', 'HEAD') | Should -Be $latestCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$githubPath", 'rev-parse', 'main') | Should -Be $latestCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $initialCommit
    }

    It 'Rejects GitHub checkout paths overlapping either existing repository: <Case>' -ForEach @(
        @{ Case = 'operator root' }, @{ Case = 'operator child' }, @{ Case = 'operator parent' }
        @{ Case = 'Azure DevOps root' }, @{ Case = 'Azure DevOps child' }
    ) {
        $operatorPath = Join-Path $syncRoot 'operator'
        $path = switch ($Case) {
            'operator root' { $operatorPath }
            'operator child' { Join-Path $operatorPath 'nested' }
            'operator parent' { $syncRoot }
            'Azure DevOps root' { $checkoutPath }
            'Azure DevOps child' { Join-Path $checkoutPath 'nested' }
        }
        { Assert-GitHubSourceCheckoutPath -Path $path -SourceRoot $operatorPath `
            -PipelineRepositoryPath $checkoutPath -RepositoryUrl $githubPath } |
            Should -Throw '*must be separate*'
    }

    It 'Rejects a GitHub checkout whose origin points at the Azure DevOps repository' {
        { Assert-GitHubSourceCheckoutPath -Path $checkoutPath -SourceRoot (Join-Path $syncRoot 'operator') `
            -PipelineRepositoryPath (Join-Path $syncRoot 'other-devops') -RepositoryUrl $githubPath } |
            Should -Throw '*configured GitHub repository*'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $initialCommit
    }

    It 'Rejects a checkout whose remote uses a different protocol' {
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'remote', 'set-url', 'origin', 'http://github.com/example/workload.git') | Out-Null
        { Assert-GitHubSourceCheckoutPath -Path $checkoutPath -SourceRoot (Join-Path $syncRoot 'operator') `
            -PipelineRepositoryPath (Join-Path $syncRoot 'other-devops') -RepositoryUrl 'https://github.com/example/workload.git' } |
            Should -Throw '*configured GitHub repository*'
    }

    It 'Rejects GitHub checkout junctions instead of modifying their targets' {
        $junction = Join-Path $syncRoot 'github-link'
        New-Item -ItemType Junction -Path $junction -Target $seedPath | Out-Null
        { Assert-GitHubSourceCheckoutPath -Path $junction -SourceRoot (Join-Path $syncRoot 'operator') `
            -PipelineRepositoryPath $checkoutPath -RepositoryUrl $githubPath } |
            Should -Throw '*symbolic links or junctions*'
        Get-Content "$seedPath\source\Global\ProjectSettings.yml" | Should -Be 'remote-project'
    }

    It 'Keeps local commits private and rejects divergent GitHub updates without merging them' {
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'remote', 'set-url', 'origin', $githubPath) | Out-Null
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main' -LocalOnly
        Set-Content -LiteralPath (Join-Path $checkoutPath 'private.txt') -Value 'local-only'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'add', 'private.txt') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-m', 'Private local change',
            '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        $privateCommit = Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD')
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main' -LocalOnly
        Invoke-RepositoryGit -Arguments @("--git-dir=$githubPath", 'rev-parse', 'main') | Should -Be $sourceCommit

        Set-Content -LiteralPath (Join-Path $seedPath 'README.md') -Value 'divergent-source-update'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-am', 'Divergent source update',
            '-m', 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        { Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main' -LocalOnly } |
            Should -Throw '*failed*'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $privateCommit
        Get-Content (Join-Path $checkoutPath 'private.txt') | Should -Be 'local-only'
    }

    It 'Synchronizes repeated GitHub pushes and preserves local configuration' {
        $projectPath = Join-Path $checkoutPath 'source\Global\ProjectSettings.yml'
        $azurePath = Join-Path $checkoutPath 'source\Global\Azure.yml'
        Set-Content -LiteralPath $projectPath -Value 'local-project'
        Set-Content -LiteralPath $azurePath -Value 'local-azure'
        $branch = Get-GitHubRepositoryHead -RepositoryUrl $githubPath

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch $branch

        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $sourceCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $sourceCommit
        Get-Content -LiteralPath $projectPath -Raw | Should -Be "local-project$([Environment]::NewLine)"
        Get-Content -LiteralPath $azurePath -Raw | Should -Be "local-azure$([Environment]::NewLine)"

        Set-Content -LiteralPath (Join-Path $seedPath 'README.md') -Value 'version-three'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-am', 'Another GitHub update') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        $latestCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch $branch
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch $branch

        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $latestCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $latestCommit
        Get-Content -LiteralPath $azurePath -Raw | Should -Be "local-azure$([Environment]::NewLine)"
    }

    It 'Stops before remote changes when local code has uncommitted edits' {
        Set-Content -LiteralPath (Join-Path $checkoutPath 'README.md') -Value 'local-edit'

        { Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main' } |
            Should -Throw '*edits outside*'

        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $initialCommit
        Get-Content -LiteralPath (Join-Path $checkoutPath 'README.md') -Raw | Should -Be "local-edit$([Environment]::NewLine)"
    }

    It 'Refuses to overwrite commits made only in Azure DevOps' {
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'config', 'user.name', 'Sync test') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'config', 'user.email', 'sync@example.invalid') | Out-Null
        Set-Content -LiteralPath (Join-Path $checkoutPath 'README.md') -Value 'devops-only'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-am', 'DevOps-only commit') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'push', 'origin', 'main') | Out-Null
        $divergentCommit = Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD')
        $freshCheckout = Join-Path $syncRoot 'fresh-checkout'
        Invoke-RepositoryGit -Arguments @('clone', $githubPath, $freshCheckout) | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $freshCheckout, 'remote', 'set-url', 'origin', $devopsPath) | Out-Null

        { Sync-GitHubRepository -RepositoryPath $freshCheckout -RepositoryUrl $githubPath -Branch 'main' } |
            Should -Throw '*Git command*push*failed*'

        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $divergentCommit
    }

    It 'Merges GitHub updates while preserving committed customizations and local configuration' {
        $customizationPath = Join-Path $checkoutPath 'pipeline-settings.yml'
        $azurePath = Join-Path $checkoutPath 'source\Global\Azure.yml'
        Set-Content -LiteralPath $customizationPath -Value 'local-pool'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'add', 'pipeline-settings.yml') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-m', 'Pipeline customization') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'push', 'origin', 'main') | Out-Null
        $customizationCommit = Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD')
        Set-Content -LiteralPath $azurePath -Value 'local-azure'

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main'

        $mergedCommit = Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD')
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $mergedCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'merge-base', $mergedCommit, $sourceCommit) | Should -Be $sourceCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'merge-base', $mergedCommit, $customizationCommit) | Should -Be $customizationCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$githubPath", 'rev-parse', 'main') | Should -Be $sourceCommit
        Get-Content -LiteralPath $customizationPath -Raw | Should -Be "local-pool$([Environment]::NewLine)"
        Get-Content -LiteralPath (Join-Path $checkoutPath 'README.md') -Raw | Should -Be "version-two$([Environment]::NewLine)"
        Get-Content -LiteralPath $azurePath -Raw | Should -Be "local-azure$([Environment]::NewLine)"

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $mergedCommit
    }

    It 'Preserves and publishes local commits when GitHub is already integrated' {
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'fetch', $githubPath, 'main') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'merge', '--ff-only', $sourceCommit) | Out-Null
        Set-Content -LiteralPath (Join-Path $checkoutPath 'README.md') -Value 'customized'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-am', 'Local customization') | Out-Null
        $localCommit = Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD')

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main'

        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $localCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $localCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$githubPath", 'rev-parse', 'main') | Should -Be $sourceCommit
    }

    It 'Aborts conflicting merges while preserving local commits and configuration' {
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'config', 'user.name', 'Sync test') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'config', 'user.email', 'sync@example.invalid') | Out-Null
        Set-Content -LiteralPath (Join-Path $checkoutPath 'README.md') -Value 'local-only'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-am', 'Local-only commit') | Out-Null
        $localCommit = Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD')
        $azurePath = Join-Path $checkoutPath 'source\Global\Azure.yml'
        Set-Content -LiteralPath $azurePath -Value 'local-azure'

        { Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main' } |
            Should -Throw '*merge was aborted*'

        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $initialCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $localCommit
        Get-Content -LiteralPath $azurePath -Raw | Should -Be "local-azure$([Environment]::NewLine)"
        Get-Content -LiteralPath (Join-Path $checkoutPath 'README.md') -Raw | Should -Be "local-only$([Environment]::NewLine)"
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'diff', '--cached', '--name-only') | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $checkoutPath '.git\MERGE_HEAD') | Should -BeFalse
    }

    It 'Preserves local configuration when an untracked file blocks the checkout update' {
        $projectPath = Join-Path $checkoutPath 'source\Global\ProjectSettings.yml'
        Set-Content -LiteralPath $projectPath -Value 'local-project'
        Set-Content -LiteralPath (Join-Path $seedPath 'new-file.txt') -Value 'remote-file'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'New file') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main') | Out-Null
        Set-Content -LiteralPath (Join-Path $checkoutPath 'new-file.txt') -Value 'local-untracked'

        { Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main' } |
            Should -Throw '*Git command*merge*failed*'

        Get-Content -LiteralPath $projectPath -Raw | Should -Be "local-project$([Environment]::NewLine)"
        Get-Content -LiteralPath (Join-Path $checkoutPath 'new-file.txt') -Raw | Should -Be "local-untracked$([Environment]::NewLine)"
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $initialCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $initialCommit
    }

    It 'Lists every GitHub branch and defaults to <Expected> for current branch <Current>' -ForEach @(
        @{ Current = ''; Expected = 'main' }
        @{ Current = 'feature/pipelines'; Expected = 'feature/pipelines' }
        @{ Current = 'removed-branch'; Expected = 'main' }
    ) {
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main:refs/heads/feature/pipelines') | Out-Null
        $menu = [Collections.Generic.List[string]]::new()
        Mock Write-Host { $menu.Add([string]$Object) }
        Mock Read-Host { '' }

        Select-GitHubRepositoryBranch -RepositoryUrl $githubPath -CurrentBranch $Current | Should -Be $Expected

        ($menu -join "`n") | Should -Match '\[1\] feature/pipelines'
        ($menu -join "`n") | Should -Match '\[2\] main \(GitHub default'
    }

    It 'Accepts a branch <Selection> and retries an invalid selection without silently defaulting' -ForEach @(
        @{ Selection = '1' }
        @{ Selection = 'feature/pipelines' }
    ) {
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'main:refs/heads/feature/pipelines') | Out-Null
        $answers = [Collections.Generic.Queue[string]]::new()
        $answers.Enqueue('999')
        $answers.Enqueue($Selection)
        Mock Read-Host { $answers.Dequeue() }
        Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        Mock Write-Warning {}

        Select-GitHubRepositoryBranch -RepositoryUrl $githubPath | Should -Be 'feature/pipelines'

        Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $Prompt -like 'Select pipeline branch*' }
        Should -Invoke Write-Warning -Times 1 -Exactly
        { Select-GitHubRepositoryBranch -RepositoryUrl $githubPath -RequestedBranch 'missing' } |
            Should -Throw "*branch 'missing' is not available*"
    }

    It 'Creates a selected GitHub-only branch without carrying over commits from the previous local branch' {
        Set-Content -LiteralPath (Join-Path $checkoutPath 'main-only.txt') -Value 'local-main-work'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'add', 'main-only.txt') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'commit', '-m', 'Local main work') | Out-Null
        $mainCommit = Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD')
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'switch', '--create', 'feature/pipelines') | Out-Null
        Set-Content -LiteralPath (Join-Path $seedPath 'feature.txt') -Value 'feature-pipelines'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', 'feature.txt') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'Feature pipelines') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'feature/pipelines') | Out-Null
        $featureCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')
        Set-Content -LiteralPath (Join-Path $checkoutPath 'source\Global\Azure.yml') -Value 'local-azure'

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'feature/pipelines'

        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'symbolic-ref', '--short', 'HEAD') | Should -Be 'feature/pipelines'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $featureCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'main') | Should -Be $mainCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $initialCommit
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'feature/pipelines') | Should -Be $featureCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', '--abbrev-ref', '@{upstream}') | Should -Be 'origin/feature/pipelines'
        (Get-Content -LiteralPath (Join-Path $checkoutPath 'source\Global\Azure.yml') -Raw).Trim() | Should -Be 'local-azure'
        Test-Path -LiteralPath (Join-Path $checkoutPath 'main-only.txt') | Should -BeFalse

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'main'
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'feature/pipelines'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $featureCommit
    }

    It 'Uses an existing Azure DevOps branch and preserves its custom commits' {
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'switch', '--create', 'feature/pipelines') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'feature/pipelines') | Out-Null
        Set-Content -LiteralPath (Join-Path $seedPath 'custom-pool.txt') -Value 'devops-customization'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', 'custom-pool.txt') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'DevOps customization') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $devopsPath, 'feature/pipelines') | Out-Null
        $customCommit = Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rev-parse', 'HEAD')

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'feature/pipelines'

        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $customCommit
        (Get-Content -LiteralPath (Join-Path $checkoutPath 'custom-pool.txt') -Raw).Trim() | Should -Be 'devops-customization'
    }

    It 'Stops a blocked branch switch without changing local commits or configuration' {
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'switch', '--create', 'feature/pipelines') | Out-Null
        Set-Content -LiteralPath (Join-Path $seedPath 'feature.txt') -Value 'remote-feature'
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'add', 'feature.txt') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'Feature file') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'feature/pipelines') | Out-Null
        Set-Content -LiteralPath (Join-Path $checkoutPath 'feature.txt') -Value 'local-untracked'
        Set-Content -LiteralPath (Join-Path $checkoutPath 'source\Global\Azure.yml') -Value 'local-azure'

        { Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'feature/pipelines' } |
            Should -Throw '*Git command*switch*failed*'

        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'rev-parse', 'HEAD') | Should -Be $initialCommit
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'symbolic-ref', '--short', 'HEAD') | Should -Be 'main'
        Invoke-RepositoryGit -Arguments @("--git-dir=$devopsPath", 'rev-parse', 'main') | Should -Be $initialCommit
        (Get-Content -LiteralPath (Join-Path $checkoutPath 'source\Global\Azure.yml') -Raw).Trim() | Should -Be 'local-azure'
        (Get-Content -LiteralPath (Join-Path $checkoutPath 'feature.txt') -Raw).Trim() | Should -Be 'local-untracked'
    }

    It 'Preserves configuration when the selected branch does not track the local YAML files' {
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'switch', '--create', 'feature/pipeline-only') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'rm', 'source/Global/Azure.yml', 'source/Global/ProjectSettings.yml') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'commit', '-m', 'Pipeline-only branch') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $seedPath, 'push', $githubPath, 'feature/pipeline-only') | Out-Null
        Set-Content -LiteralPath (Join-Path $checkoutPath 'source\Global\Azure.yml') -Value 'local-azure'

        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'feature/pipeline-only'
        Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $githubPath -Branch 'feature/pipeline-only'

        (Get-Content -LiteralPath (Join-Path $checkoutPath 'source\Global\Azure.yml') -Raw).Trim() | Should -Be 'local-azure'
        Invoke-RepositoryGit -Arguments @('-C', $checkoutPath, 'symbolic-ref', '--short', 'HEAD') | Should -Be 'feature/pipeline-only'
    }
}

Describe 'Lab script path isolation' {
    It 'Keeps Azure provisioning independent of AutomatedLab scripts' {
        $labRoot = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab'
        $crossPathReferences = @(
            @{
                Path    = Join-Path -Path $labRoot -ChildPath 'Azure'
                Sibling = 'AutomatedLab'
            }
        ) | ForEach-Object {
            $pattern = "(?i)\.\.[\\/]" + [regex]::Escape($_.Sibling) + "[\\/]"
            Get-ChildItem -LiteralPath $_.Path -Filter '*.ps1' -File -Recurse |
                Select-String -Pattern $pattern
        }

        $crossPathReferences | Should -BeNullOrEmpty
    }
}

Describe 'Azure repository import step' {
    It 'Keeps GitHub import and local checkout creation in its own script' {
        $labRoot = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab'
        $bootstrapPath = Join-Path -Path $labRoot -ChildPath 'Start Azure Lab.ps1'
        $importPath = Join-Path -Path $labRoot -ChildPath 'Azure\05 Import GitHub Repository.ps1'
        $bootstrapContent = Get-Content -LiteralPath $bootstrapPath -Raw
        $importTokens = $null
        $importErrors = $null
        $importAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $importPath,
            [ref]$importTokens,
            [ref]$importErrors
        )

        Test-Path -LiteralPath $importPath -PathType Leaf | Should -BeTrue
        $bootstrapContent | Should -Match ([regex]::Escape('Azure\05 Import GitHub Repository.ps1'))
        $importErrors | Should -BeNullOrEmpty
        $importAst.FindAll({ param($astNode) $astNode -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true).Name |
            Should -Contain 'Ensure-AzureDevOpsRepository'
        $bootstrapContent | Should -Not -Match 'function Ensure-AzureDevOpsRepository'
    }
}

Describe 'Project settings credential bootstrap' {
    It 'Prepares KDBX credentials before importing the Azure DevOps repository' {
        $bootstrapPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Start Azure Lab.ps1'
        $bootstrapContent = Get-Content -LiteralPath $bootstrapPath -Raw
        $credentialStage = $bootstrapContent.IndexOf("Name 'bootstrap-project-settings'", [StringComparison]::Ordinal)
        $importStage = $bootstrapContent.IndexOf("Name 'import-repository'", [StringComparison]::Ordinal)

        $credentialStage | Should -BeGreaterThan -1
        $credentialStage | Should -BeLessThan $importStage
    }

    It 'Opens the configured organization and stores validated credentials without writing them to YAML' {
        $scriptPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Azure\04 Setup Project Settings KDBX.ps1'
        $content = Get-Content -LiteralPath $scriptPath -Raw
        $tokens = $null
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            $scriptPath,
            [ref]$tokens,
            [ref]$parseErrors
        ) | Out-Null

        $parseErrors | Should -BeNullOrEmpty
        $content | Should -Match 'Read-M365DscValidatedInput .* -AsSecureString'
        $content | Should -Match 'Get-M365DscAzureDevOpsPatValidationError'
        $content | Should -Match 'Set-M365DscSecretJson'
        $content | Should -Not -Match '(?im)^\s*(Set-Content|Out-File)\b'
    }
}

Describe 'Azure worker lifecycle module loading' {
    It 'Loads the repository-pinned Az modules before connecting to Azure in <ScriptName>' -ForEach @(
        @{ ScriptName = '88 Start Workers.ps1' }
        @{ ScriptName = '89 Stop Workers.ps1' }
    ) {
        $scriptPath = Join-Path -Path $PSScriptRoot -ChildPath "..\..\lab\Azure\$ScriptName"
        $scriptContent = Get-Content -LiteralPath $scriptPath -Raw

        $scriptContent | Should -Match 'Import-Module -Name Az\.Accounts -RequiredVersion \$requiredModuleVersions'
        $scriptContent | Should -Match 'Import-Module -Name Az\.Compute -RequiredVersion \$requiredModuleVersions'
        $scriptContent.IndexOf('Import-Module -Name Az.Compute') |
            Should -BeLessThan $scriptContent.IndexOf('Import-Module -Name $PSScriptRoot\AzHelpers.psm1')
        $scriptContent.IndexOf('Import-Module -Name $PSScriptRoot\AzHelpers.psm1') |
            Should -BeLessThan $scriptContent.IndexOf('Connect-M365Dsc @param')
        $scriptContent.IndexOf('Invoke Isolated Script.ps1') |
            Should -BeLessThan $scriptContent.IndexOf('$requiredModulesPath =')
        $scriptContent | Should -Match '-ScriptPath \$PSCommandPath -Arguments \$PSBoundParameters'
        $scriptContent | Should -Not -Match 'requires a fresh PowerShell session'
    }

    It 'Stops startup before configuration or sign-in when Az.Compute cannot load' {
        $scriptPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Azure\88 Start Workers.ps1'
        $originalModulePath = $env:PSModulePath
        Mock Get-Module { @() }
        Mock Import-Module {
            if ($Name -eq 'Az.Compute') { throw 'Compute assembly conflict' }
            throw 'Unexpected module import'
        }
        Mock Import-Module {} -ParameterFilter { $Name -eq 'Az.Accounts' }

        try
        {
            { & $scriptPath -EnvironmentName Test -InIsolatedProcess } |
                Should -Throw '*Failed to load the pinned Azure PowerShell modules*Compute assembly conflict*'
            Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'Az.Compute' -and $RequiredVersion -and $ErrorAction -eq 'Stop'
            }
            Should -Invoke Import-Module -Times 0 -Exactly -ParameterFilter { $Name -like '*AzHelpers.psm1' }
        }
        finally
        {
            $env:PSModulePath = $originalModulePath
        }
    }

    It 'Runs repeated invocations in clean children while preserving the parent session with <Label>' -ForEach @(
        @{ Label = 'multiple environments'; Environments = @('Test', "Dev's environment") }
        @{ Label = 'one environment'; Environments = @('Test') }
    ) {
        $runner = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Invoke Isolated Script.ps1'
        $fixture = Join-Path $TestDrive "worker's script.ps1"
        $resultPath = Join-Path $TestDrive 'worker result.json'
        @'
param([string[]]$EnvironmentName, [string]$ResultPath, [switch]$InIsolatedProcess)
@{
    Pid = $PID
    Environments = $EnvironmentName
    Isolated = [bool]$InIsolatedProcess
    LoadedProbe = [bool](Get-Module Az.IsolationProbe)
    WorkingDirectory = (Get-Location).Path
} | ConvertTo-Json | Set-Content -LiteralPath $ResultPath
'@ | Set-Content -LiteralPath $fixture
        $probe = New-Module -Name Az.IsolationProbe -ScriptBlock {}
        Import-Module $probe

        try
        {
            $childPids = foreach ($iteration in 1..2)
            {
                & $runner -ScriptPath $fixture -Arguments @{
                    EnvironmentName = $Environments
                    ResultPath = $resultPath
                }
                $result = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
                $result.Pid | Should -Not -Be $PID
                $result.Environments | Should -Be $Environments
                $result.Isolated | Should -BeTrue
                $result.LoadedProbe | Should -BeFalse
                $result.WorkingDirectory | Should -Be (Get-Location).Path
                Get-Module Az.IsolationProbe | Should -Not -BeNullOrEmpty
                $result.Pid
            }
            @($childPids | Select-Object -Unique).Count | Should -Be 2
        }
        finally
        {
            Remove-Module $probe
        }
    }

    It 'Reports a child failure to the caller rather than returning success' {
        $runner = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Invoke Isolated Script.ps1'
        $fixture = Join-Path $TestDrive 'failed worker.ps1'
        "param([switch]`$InIsolatedProcess); throw 'Worker failure fixture'" |
            Set-Content -LiteralPath $fixture

        { & $runner -ScriptPath $fixture } | Should -Throw '*failed with exit code 1*'
    }

    It 'Propagates operator cancellation distinctly from an operation failure' {
        $runner = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Invoke Isolated Script.ps1'
        $fixture = Join-Path $TestDrive 'cancelled operation.ps1'
        "throw [OperationCanceledException]::new('Input cancelled by the operator.')" |
            Set-Content -LiteralPath $fixture
        { & $runner -ScriptPath $fixture } | Should -Throw '*Input cancelled in the isolated process*'
    }

    It 'Supports ordinary scripts without an isolation switch and scopes module paths and working directory to the child' {
        $runner = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Invoke Isolated Script.ps1'
        $fixture = Join-Path $TestDrive 'ordinary operation.ps1'
        $resultPath = Join-Path $TestDrive 'ordinary result.json'
        $modulePath = Join-Path $TestDrive 'RequiredModules'
        $null = New-Item -ItemType Directory -Path $modulePath -Force
        @'
param([string]$ResultPath, [switch]$Preview)
@{
    Preview = [bool]$Preview
    ModulePath = ($env:PSModulePath -split [IO.Path]::PathSeparator)[0]
    WorkingDirectory = (Get-Location).Path
} | ConvertTo-Json | Set-Content -LiteralPath $ResultPath
'@ | Set-Content -LiteralPath $fixture
        $originalModulePath = $env:PSModulePath
        $originalDirectory = (Get-Location).Path
        & $runner -ScriptPath $fixture -Arguments @{ ResultPath = $resultPath; Preview = $true } `
            -WorkingDirectory $TestDrive -RequiredModulesPath $modulePath
        $result = Get-Content -LiteralPath $resultPath -Raw | ConvertFrom-Json
        $result.Preview | Should -BeTrue
        $result.ModulePath | Should -Be $modulePath
        $result.WorkingDirectory | Should -Be $TestDrive
        $env:PSModulePath | Should -Be $originalModulePath
        (Get-Location).Path | Should -Be $originalDirectory
    }
}

Describe 'Worker removal module loading' {
    It 'Loads the pinned Microsoft Graph application modules before connecting for <ScriptPath>' -ForEach @(
        @{ ScriptPath = '..\..\lab\AutomatedLab\96 Remove Workers.ps1' }
        @{ ScriptPath = '..\..\lab\Azure\96 Remove Workers.ps1' }
    ) {
        $scriptPath = Join-Path -Path $PSScriptRoot -ChildPath $ScriptPath
        $scriptContent = Get-Content -LiteralPath $scriptPath -Raw

        $scriptContent | Should -Match 'Import-Module -Name Microsoft\.Graph\.Applications -RequiredVersion \$requiredModuleVersions'
        $scriptContent | Should -Match 'Import-Module -Name Microsoft\.Graph\.Identity\.DirectoryManagement -RequiredVersion \$requiredModuleVersions'
        $scriptContent.IndexOf('Import-Module -Name Microsoft.Graph.Applications') |
            Should -BeLessThan $scriptContent.IndexOf('Import-Module -Name $PSScriptRoot\AzHelpers.psm1')
        $scriptContent.IndexOf('Import-Module -Name $PSScriptRoot\AzHelpers.psm1') |
            Should -BeLessThan $scriptContent.IndexOf('Connect-M365Dsc @param')
        $scriptContent | Should -Match 'Already-loaded Azure or Graph modules'
    }
}

Describe 'Azure bootstrap session isolation' {
    It 'Stops before setup when Az.Accounts is already loaded' {
        Mock Get-Module { [pscustomobject]@{ Name = 'Az.Accounts' } }

        { Assert-FreshAzureSession } | Should -Throw '*fresh elevated PowerShell 7 session*'
    }

    It 'Propagates preparation script failures to the bootstrap stage' {
        $preparationScript = Join-Path -Path $TestDrive -ChildPath 'failed-preparation.ps1'
        "throw 'Simulated preparation failure'" | Set-Content -LiteralPath $preparationScript

        { Invoke-LabScript -Path $preparationScript } | Should -Throw '*Simulated preparation failure*'
    }

    It 'Makes the preparation script terminate when an Azure assembly is already loaded' {
        $preparationPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Azure\00 Prep.ps1'
        $tokens = $null
        $parseErrors = $null
        $preparationAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $preparationPath,
            [ref]$tokens,
            [ref]$parseErrors
        )
        $parseErrors | Should -BeNullOrEmpty
        $sessionGuard = $preparationAst.Find({
                param($astNode)
                $astNode -is [System.Management.Automation.Language.IfStatementAst] -and
                $astNode.Extent.Text -match '\$loadedAzAccounts' -and
                $astNode.Extent.Text -match '\$assemblyLoading'
            }, $true)

        $sessionGuard | Should -Not -BeNullOrEmpty
        $sessionGuard.Extent.Text | Should -Match '\bthrow\b'
        $sessionGuard.Extent.Text | Should -Not -Match '\breturn\b'
    }
}

Describe 'Azure bootstrap Bicep download fallback' {
    BeforeAll {
        $createVmsStage = $bootstrapAst.Find({
                param($astNode)
                $astNode -is [System.Management.Automation.Language.CommandAst] -and
                $astNode.GetCommandName() -eq 'Invoke-BootstrapStage' -and
                $astNode.Extent.Text -match '-Index 12\b'
            }, $true)
        $action = $createVmsStage.CommandElements |
            Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }
        $script:createVmsAction = $action.ScriptBlock.GetScriptBlock()
        function Test-BicepVersion { param($VersionArgument) $global:LASTEXITCODE = 0 }
    }

    BeforeEach {
        $script:previousLocalAppData = $env:LOCALAPPDATA
        $script:previousBicepPath = $env:PATH
        $env:LOCALAPPDATA = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:bicepInstallDirectory = Join-Path $env:LOCALAPPDATA 'Programs\Bicep CLI'
        $script:bicepExecutablePath = Join-Path $script:bicepInstallDirectory 'bicep.exe'
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value 'mock Bicep executable'
        }
        Mock Start-Process { [pscustomobject]@{ ExitCode = 0 } }
    }

    AfterEach {
        $env:LOCALAPPDATA = $script:previousLocalAppData
        $env:PATH = $script:previousBicepPath
    }

    It 'Installs the official architecture-specific release and makes it discoverable in this session' {
        Install-BicepCliFromRelease
        Add-BicepInstallDirectoriesToPath

        Test-Path -LiteralPath $script:bicepExecutablePath -PathType Leaf | Should -BeTrue
        @($env:PATH -split [regex]::Escape([string][IO.Path]::PathSeparator)) |
            Should -Contain $script:bicepInstallDirectory
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $Uri -eq "https://github.com/Azure/bicep/releases/latest/download/bicep-win-$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()).exe"
        }
        Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
            $FilePath -like '*bicep-download-*.exe' -and $ArgumentList -eq '--version' -and $Wait -and $PassThru
        }
        Get-ChildItem -LiteralPath $script:bicepInstallDirectory -Filter 'bicep-download-*' | Should -BeNullOrEmpty
    }

    It 'Removes a partial download and propagates the download failure' {
        Mock Invoke-WebRequest {
            Set-Content -LiteralPath $OutFile -Value 'partial download'
            throw 'Synthetic Bicep download failure'
        }

        { Install-BicepCliFromRelease } | Should -Throw '*Synthetic Bicep download failure*'

        Test-Path -LiteralPath $script:bicepExecutablePath | Should -BeFalse
        Get-ChildItem -LiteralPath $script:bicepInstallDirectory | Should -BeNullOrEmpty
        Should -Invoke Start-Process -Times 0
    }

    It 'Continues phase 12 without Bicep or Winget by installing Bicep before invoking VM creation' {
        $repositoryRoot = Join-Path $PSScriptRoot '..\..'
        $script:targetEnvironmentNames = @('Dev')
        $script:secureBuildAgentPassword = ConvertTo-SecureString 'synthetic-worker-password' -AsPlainText -Force
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'winget' }
        Mock Get-Command {
            if (Test-Path -LiteralPath $script:bicepExecutablePath -PathType Leaf)
            {
                [pscustomobject]@{ Source = 'Test-BicepVersion' }
            }
        } -ParameterFilter { $Name -eq 'bicep' }
        Mock Test-BicepVersion { $global:LASTEXITCODE = 0 }
        Mock Invoke-LabScript {}
        try
        {
            & $script:createVmsAction

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly
            Should -Invoke Test-BicepVersion -Times 1 -Exactly -ParameterFilter { $VersionArgument -eq '--version' }
            Should -Invoke Invoke-LabScript -Times 1 -Exactly -ParameterFilter {
                $Path -like '*30 Create Agent VMs.ps1' -and $Arguments.EnvironmentName -contains 'Dev' -and
                $Arguments.BuildAgentPassword -is [securestring]
            }
        }
        finally
        {
            if ($script:secureBuildAgentPassword)
            {
                $script:secureBuildAgentPassword.Dispose()
                $script:secureBuildAgentPassword = $null
            }
        }
    }

    It 'Rejects a downloaded executable that fails its version check' {
        Mock Start-Process { [pscustomobject]@{ ExitCode = 17 } }

        { Install-BicepCliFromRelease } | Should -Throw '*version check*17*'

        Test-Path -LiteralPath $script:bicepExecutablePath | Should -BeFalse
        Get-ChildItem -LiteralPath $script:bicepInstallDirectory | Should -BeNullOrEmpty
    }
}

Describe 'Azure bootstrap dependency restore' {
    It 'Runs the dependency resolver directly in an isolated PowerShell process' {
        $labRoot = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab'
        $bootstrapPath = Join-Path -Path $labRoot -ChildPath 'Start Azure Lab.ps1'
        $bootstrapContent = Get-Content -LiteralPath $bootstrapPath -Raw

        $bootstrapContent | Should -Match ([regex]::Escape("ChildPath 'Resolve-Dependency.ps1'"))
        $bootstrapContent | Should -Match ([regex]::Escape('$dependencyRestoreArguments = @(''-UsePSResourceGet'')'))
        $bootstrapContent | Should -Match ([regex]::Escape('$dependencyRestoreArguments += ''-WithYAML'''))
        $bootstrapContent | Should -Match ([regex]::Escape('$dependencyRestoreArguments += ''-WithYAML:$false'''))
        $bootstrapContent | Should -Match ([regex]::Escape('Invoke-BootstrapChildScript -Path $sourceDependencyScript'))
        $bootstrapContent | Should -Not -Match ([regex]::Escape('-File $sourceBuildScript -UsePSResourceGet -ResolveDependency'))
    }

    It 'Adds an existing Bicep install directory to the process PATH' {
        $previousPath = $env:PATH
        $installDirectory = Join-Path -Path $TestDrive -ChildPath 'Bicep CLI'
        $null = New-Item -ItemType Directory -Path $installDirectory -Force
        $executablePath = Join-Path -Path $installDirectory -ChildPath 'bicep.exe'
        Set-Content -LiteralPath $executablePath -Value 'test executable'
        try
        {
            Add-BicepInstallDirectoriesToPath -ExecutablePaths @($executablePath)

            @($env:PATH -split [regex]::Escape([string][IO.Path]::PathSeparator)) |
                Should -Contain $installDirectory
        }
        finally
        {
            $env:PATH = $previousPath
        }
    }

    It 'Runs the Azure-specific build initialization workflow in a clean process' {
        $bootstrapPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Start Azure Lab.ps1'
        $bootstrapContent = Get-Content -LiteralPath $bootstrapPath -Raw
        $buildConfigurationPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\build.yaml'
        $buildConfiguration = Get-Content -LiteralPath $buildConfigurationPath -Raw

        $bootstrapContent | Should -Match ([regex]::Escape("Invoke-BootstrapChildScript -Path `$sourceBuildScript -Arguments @{ Tasks = 'azureinit' }"))
        $buildConfiguration | Should -Match '(?ms)^\s+azureinit:\s*\r?\n\s+- test7\s*\r?\n\s+- LoadDatumConfigData\s*\r?\n\s+- ConfigDataPreparation'
        $bootstrapContent | Should -Not -Match ([regex]::Escape('-Tasks shellinit'))
        $bootstrapContent | Should -Not -Match ([regex]::Escape('-Tasks init'))
    }

    It 'Keeps checkpoint restart separate from forced dependency restoration' {
        $bootstrapPath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\lab\Start Azure Lab.ps1'
        $bootstrapContent = Get-Content -LiteralPath $bootstrapPath -Raw

        $bootstrapContent | Should -Match '\[switch\]\$ForceDependencyRestore'
        $bootstrapContent | Should -Match ([regex]::Escape('-ForceRestore:$ForceDependencyRestore'))
        $bootstrapContent | Should -Not -Match ([regex]::Escape('-ForceRestore:$Restart'))
    }

    It 'Skips dependency restore only when every required package version is present' {
        $repositoryRoot = (Resolve-Path (Join-Path -Path $PSScriptRoot -ChildPath '..\..')).Path
        $requiredModules = Import-PowerShellDataFile (Join-Path -Path $repositoryRoot -ChildPath 'RequiredModules.psd1')
        $resolverDefaults = Import-PowerShellDataFile (Join-Path -Path $repositoryRoot -ChildPath 'Resolve-Dependency.psd1')
        $requirements = foreach ($entry in $requiredModules.GetEnumerator() | Where-Object Key -ne 'PSDependOptions')
        {
            $version = if ($entry.Value -is [System.Collections.IDictionary]) { [string]$entry.Value.Version } else { [string]$entry.Value }
            @{ Name = $entry.Key; Version = $version }
        }
        $requirements += @{ Name = 'PSDepend'; Version = 'latest' }
        if ($resolverDefaults.WithYAML) { $requirements += @{ Name = 'PowerShell-Yaml'; Version = 'latest' } }
        if ($resolverDefaults.UsePSResourceGet) { $requirements += @{ Name = 'Microsoft.PowerShell.PSResourceGet'; Version = [string]$resolverDefaults.PSResourceGetVersion } }
        if ($resolverDefaults.UsePowerShellGetCompatibilityModule) { $requirements += @{ Name = 'PowerShellGet'; Version = [string]$resolverDefaults.UsePowerShellGetCompatibilityModuleVersion } }

        $requiredModulesPath = Join-Path -Path $TestDrive -ChildPath 'RequiredModules'
        $dependencyModuleFixtures = @(
            foreach ($requirement in $requirements)
            {
                $version = $requirement.Version
                $prerelease = $null
                if ($version -match '^(.+)-([^-]+)$')
                {
                    $version = $Matches[1]
                    $prerelease = $Matches[2]
                }
                if ($version -eq 'latest') { $version = '1.0.0' }

                [pscustomobject]@{
                    Name        = $requirement.Name
                    ModuleBase  = $requiredModulesPath
                    Version     = [version]$version
                    PrivateData = @{ PSData = @{ Prerelease = $prerelease } }
                }
            }
        )
        $previousFixtures = Get-Variable -Name 'AzureBootstrapDependencyModuleFixtures' -Scope Global -ErrorAction SilentlyContinue
        $global:AzureBootstrapDependencyModuleFixtures = $dependencyModuleFixtures
        Mock Get-Module { $global:AzureBootstrapDependencyModuleFixtures }
        try
        {
            Test-SourceDependencyRestoreComplete `
                -RepositoryRoot $repositoryRoot `
                -RequiredModulesPath $requiredModulesPath `
                -Verbose |
                Should -BeTrue

            Test-SourceDependencyRestoreComplete `
                -RepositoryRoot $repositoryRoot `
                -RequiredModulesPath $requiredModulesPath `
                -ForceRestore |
                Should -BeFalse

            $global:AzureBootstrapDependencyModuleFixtures = @($dependencyModuleFixtures | Where-Object Name -ne 'Az.Security')
            Test-SourceDependencyRestoreComplete `
                -RepositoryRoot $repositoryRoot `
                -RequiredModulesPath $requiredModulesPath |
                Should -BeFalse
        }
        finally
        {
            Remove-Variable -Name 'AzureBootstrapDependencyModuleFixtures' -Scope Global -ErrorAction SilentlyContinue
            if ($previousFixtures)
            {
                Set-Variable -Name 'AzureBootstrapDependencyModuleFixtures' -Scope Global -Value $previousFixtures.Value
            }
        }
    }
}

Describe '[Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)-owned Azure provisioning' {
    BeforeAll {
        $stageActions = @{}
        foreach ($command in $bootstrapAst.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Invoke-BootstrapStage'
                }, $true))
        {
            $indexParameter = @($command.CommandElements | Where-Object {
                    $_ -is [Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Index'
                })[0]
            $indexPosition = [array]::IndexOf($command.CommandElements, $indexParameter)
            $index = [int]$command.CommandElements[$indexPosition + 1].Value
            $action = @($command.CommandElements | Where-Object {
                    $_ -is [Management.Automation.Language.ScriptBlockExpressionAst]
                })[-1]
            $stageActions[$index] = [scriptblock]::Create("& $($action.Extent.Text)")
        }
        $gitExecutable = (Get-Command git).Source
    }

    BeforeEach {
        $isolationRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $repositoryRoot = Join-Path $isolationRoot 'development'
        $resolvedLocalPath = Join-Path $isolationRoot 'pipelines'
        $developmentScripts = Join-Path $repositoryRoot 'lab\Azure'
        New-Item -ItemType Directory -Path $developmentScripts, $resolvedLocalPath -Force | Out-Null
        $SecretBackend = 'Kdbx'
        $customizeWorkload = $true
        New-Item -ItemType Directory -Path "$repositoryRoot\source\Global" -Force | Out-Null
        'CustomizeWorkload: true' | Set-Content "$repositoryRoot\source\Global\ProjectSettings.yml"
        $script:ProjectName = 'Test'
        $selectedPipelineBranch = 'feature/pipelines'
        $script:targetEnvironmentNames = @('Dev')
        $script:secureBuildAgentPassword = [securestring]::new()
        $script:GitAuthorizationHeader = 'AUTHORIZATION: Basic dGVzdA=='
        Mock Add-BicepInstallDirectoriesToPath {}
        Mock Get-Command { [pscustomobject]@{ Source = $gitExecutable } } -ParameterFilter { $Name -eq 'bicep' }
        Mock Invoke-BootstrapChildScript {
            param($Path, $Arguments)
            & $Path @Arguments
            $global:LASTEXITCODE = 0
        }
    }

    AfterEach {
        if ($script:secureBuildAgentPassword) { $script:secureBuildAgentPassword.Dispose() }
    }

    It 'Executes development code for phase <Index>, not imported code' -ForEach @(
        @{ Index = 6; RelativePath = 'lab\Azure\00 Prep.ps1' }
        @{ Index = 8; RelativePath = 'build.ps1' }
        @{ Index = 9; RelativePath = 'lab\Azure\10 Setup App Registrations.ps1' }
        @{ Index = 10; RelativePath = 'lab\Azure\11 Test Connection.ps1' }
        @{ Index = 11; RelativePath = 'lab\Azure\20 Configure AzDo Project.ps1' }
        @{ Index = 12; RelativePath = 'lab\Azure\30 Create Agent VMs.ps1' }
        @{ Index = 13; RelativePath = 'lab\Azure\31 Agent Setup.ps1' }
    ) {
        $sourcePath = Join-Path $repositoryRoot $RelativePath
        @'
param($ProjectName, $Tasks, $EnvironmentName, $BuildAgentPassword, $PipelineRepositoryPath, $PipelineBranch)
[pscustomobject]@{ Origin = 'Development'; PipelineRepositoryPath = $PipelineRepositoryPath; PipelineBranch = $PipelineBranch }
'@ | Set-Content -LiteralPath $sourcePath
        $importedPath = Join-Path $resolvedLocalPath $RelativePath
        New-Item -ItemType Directory -Path (Split-Path $importedPath -Parent) -Force | Out-Null
        "throw 'Imported code must never execute'" | Set-Content -LiteralPath $importedPath
        if ($Index -eq 11)
        {
            'param($PipelineBranch, $EnvironmentName)' |
                Set-Content -LiteralPath (Join-Path $developmentScripts '21 Test Pipeline YAML.ps1')
            $publisherPath = Join-Path $repositoryRoot 'lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1'
            New-Item -ItemType Directory -Path (Split-Path $publisherPath -Parent) -Force | Out-Null
            'param($EnvironmentName)' | Set-Content -LiteralPath $publisherPath
        }

        $result = @(& $stageActions[$Index] | Where-Object { $_.Origin -eq 'Development' })

        $result.Count | Should -Be 1
        if ($Index -eq 11)
        {
            $result[0].PipelineRepositoryPath | Should -Be $resolvedLocalPath
            $result[0].PipelineBranch | Should -Be $selectedPipelineBranch
        }
    }

    It 'Skips worker credential publishing and adapted previews when customization is disabled' {
        $customizeWorkload = $false
        $projectSetupScript = Join-Path $developmentScripts '20 Configure AzDo Project.ps1'
        'param($PipelineRepositoryPath, $PipelineBranch)' | Set-Content $projectSetupScript
        Mock Invoke-LabScriptWithGitAuthorization {}
        Mock Invoke-LabScript { throw 'KDBX pipeline publishing and adapted previews must not run.' }

        & $stageActions[11]

        Should -Invoke Invoke-LabScriptWithGitAuthorization -Times 1 -Exactly
        Should -Invoke Invoke-LabScript -Times 0
    }

    It 'Accepts pipeline inputs without provisioning scripts or matching dependency pins' -ForEach @(
        @{ Backend = 'Kdbx' }
    ) {
        $paths = @('build', 'deltaReport', 'export', 'push', 'reapply', 'test') | ForEach-Object { "pipelines\$_.yml" }
        $paths += 'build.ps1', 'build.yaml', 'RequiredModules.psd1', 'source\Datum.yml'
        foreach ($relativePath in Get-M365DscPipelineCredentialAssetPaths)
        {
            $path = Join-Path $repositoryRoot $relativePath
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            'shared credential asset' | Set-Content -LiteralPath $path
        }
        foreach ($relativePath in $paths)
        {
            $path = Join-Path $resolvedLocalPath $relativePath
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            'trigger: none' | Set-Content -LiteralPath $path
        }
        "@{ DifferentPipelineDependency = '1.0.0' }" |
            Set-Content -LiteralPath (Join-Path $resolvedLocalPath 'RequiredModules.psd1')

        Get-PipelineRepositoryIssues -RepositoryPath $resolvedLocalPath -Backend $Backend -SourceRoot $repositoryRoot | Should -BeNullOrEmpty
        Remove-Item -LiteralPath (Join-Path $resolvedLocalPath 'pipelines\deltaReport.yml')
        Get-PipelineRepositoryIssues -RepositoryPath $resolvedLocalPath -Backend $Backend -SourceRoot $repositoryRoot |
            Should -BeNullOrEmpty
        $missingPath = 'build.ps1'
        Remove-Item -LiteralPath (Join-Path $resolvedLocalPath $missingPath)
        Get-PipelineRepositoryIssues -RepositoryPath $resolvedLocalPath -Backend $Backend -SourceRoot $repositoryRoot |
            Should -Match ([regex]::Escape($missingPath))
    }

    It 'Requires shared credential assets in development without requiring a separate imported workflow family' {
        foreach ($relativePath in Get-M365DscPipelineCredentialAssetPaths)
        {
            $path = Join-Path $repositoryRoot $relativePath
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            'development artifact' | Set-Content -LiteralPath $path
        }
        $paths = @('build', 'deltaReport', 'export', 'push', 'reapply', 'test') | ForEach-Object { "pipelines\$_.yml" }
        $paths += 'build.ps1','build.yaml','RequiredModules.psd1','source\Datum.yml'
        foreach ($relativePath in $paths)
        {
            $path = Join-Path $resolvedLocalPath $relativePath
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            'imported pipeline dependency' | Set-Content -LiteralPath $path
        }
        Get-PipelineRepositoryIssues -RepositoryPath $resolvedLocalPath -Backend Kdbx -SourceRoot $repositoryRoot | Should -BeNullOrEmpty
        Test-Path (Join-Path $resolvedLocalPath 'pipelines\Kdbx') | Should -BeFalse

        $missingPath = 'pipelines\credentialInitTemplate.yml'
        Remove-Item -LiteralPath (Join-Path $repositoryRoot $missingPath)
        $importedCopy = Join-Path $resolvedLocalPath $missingPath
        New-Item -ItemType Directory -Path (Split-Path $importedCopy -Parent) -Force | Out-Null
        'stale imported artifact' | Set-Content $importedCopy
        $issues = @(Get-PipelineRepositoryIssues -RepositoryPath $resolvedLocalPath -Backend Kdbx -SourceRoot $repositoryRoot)
        $issues | Should -HaveCount 1
        $issues[0] | Should -Match 'Shared pipeline credential asset'
        $issues[0] | Should -Match ([regex]::Escape($repositoryRoot))
    }

    It 'Refreshes pipeline configuration from development without copying dependencies or tools' {
        Import-Module powershell-yaml -ErrorAction Stop
        $sourceConfiguration = Join-Path $repositoryRoot 'source\Global'
        New-Item -ItemType Directory -Path $sourceConfiguration -Force | Out-Null
        $settings = @{ ProjectName = 'current-project'; CustomizeWorkload = $true; RepositoryName = 'current-repository'; AgentPoolName = 'current-pool' }
        $azure = @{ Environments = @{ Test = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; HasSharePointOnline = $true; HasExchangeOnline = $false
            Identities = @(@{ Name = 'CurrentExportIdentity' })
        } } }
        $settings | ConvertTo-Yaml | Set-Content -LiteralPath (Join-Path $sourceConfiguration 'ProjectSettings.yml')
        $azure | ConvertTo-Yaml | Set-Content -LiteralPath (Join-Path $sourceConfiguration 'Azure.yml')
        $storeDirectory = Join-Path $repositoryRoot '.local\Secrets'
        New-Item -ItemType Directory -Path $storeDirectory -Force | Out-Null
        'synthetic-operator-database' | Set-Content (Join-Path $storeDirectory 'operator.kdbx')

        Sync-PipelineRepositoryConfiguration -SourceRoot $repositoryRoot -TargetRoot $resolvedLocalPath

        $settings.ProjectName = 'updated-project'
        $azure.Environments.Test.HasExchangeOnline = $true
        $azure.Environments.Test.Identities[0].Name = 'UpdatedExportIdentity'
        $settings | ConvertTo-Yaml | Set-Content -LiteralPath (Join-Path $sourceConfiguration 'ProjectSettings.yml')
        $azure | ConvertTo-Yaml | Set-Content -LiteralPath (Join-Path $sourceConfiguration 'Azure.yml')
        Sync-PipelineRepositoryConfiguration -SourceRoot $repositoryRoot -TargetRoot $resolvedLocalPath

        $copiedSettings = Get-Content -LiteralPath (Join-Path $resolvedLocalPath 'source\Global\ProjectSettings.yml') -Raw | ConvertFrom-Yaml
        $copiedSettings.ProjectName | Should -Be 'updated-project'
        $copiedSettings.RepositoryName | Should -Be 'current-repository'
        $copiedSettings.AgentPoolName | Should -Be 'current-pool'
        $copiedAzure = Get-Content -LiteralPath (Join-Path $resolvedLocalPath 'source\Global\Azure.yml') -Raw | ConvertFrom-Yaml
        $copiedAzure.Environments.Test.HasExchangeOnline | Should -BeTrue
        $copiedAzure.Environments.Test.Identities[0].Name | Should -Be 'UpdatedExportIdentity'
        Test-Path -LiteralPath (Join-Path $resolvedLocalPath 'output') | Should -BeFalse
        @(Get-ChildItem $resolvedLocalPath -Recurse -Filter '*.kdbx' -File).Count | Should -Be 0
    }
}

Describe 'Workload checkout mutation isolation' {
    BeforeAll {
        function Initialize-TestKdbxArtifactRepositories {
            $actualSourceRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
            foreach ($relativePath in Get-M365DscPipelineCredentialAssetPaths)
            {
                $destination = Join-Path $sourceRoot $relativePath
                New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
                Copy-Item -LiteralPath (Join-Path $actualSourceRoot $relativePath) -Destination $destination
            }
            foreach ($relativePath in @('.local\Secrets\operator.kdbx','lab\Secrets\Kdbx\Store.psm1','lab\Azure\04 Setup Project Settings KDBX.ps1'))
            {
                $destination = Join-Path $sourceRoot $relativePath
                New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
                'private bootstrap fixture, not a worker artifact' | Set-Content $destination
            }
            'development build driver' | Set-Content (Join-Path $sourceRoot 'build.ps1')
            'development dependency pins' | Set-Content (Join-Path $sourceRoot 'RequiredModules.psd1')
            foreach ($relativePath in @('README.md','build.ps1','RequiredModules.psd1','source\Global\ProjectSettings.yml','.build\ConfigDataPreparation.ps1'))
            {
                $destination = Join-Path $pipelineRoot $relativePath
                New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
                "imported $relativePath" | Set-Content $destination
            }
            Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'add', '--all') | Out-Null
            Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'commit', '-m', 'Imported pipeline content') | Out-Null
            Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'push', '-u', 'origin', 'main') | Out-Null
        }
        $projectScriptPath = Join-Path $PSScriptRoot '..\..\lab\Azure\20 Configure AzDo Project.ps1'
        $tokens = $null
        $parseErrors = $null
        $projectAst = [Management.Automation.Language.Parser]::ParseFile($projectScriptPath, [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        $resolver = $projectAst.Find({
                param($node)
                $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Resolve-AzureDevOpsPipelineRepository'
            }, $true)
        . ([scriptblock]::Create($resolver.Extent.Text))
        $projectContent = Get-Content -LiteralPath $projectScriptPath -Raw
        $start = $projectContent.IndexOf("Write-Host 'Populating workload configuration without changing its template schema.'")
        $end = $projectContent.IndexOf('#                  Creating pipelines', $start)
        $pipelineAdaptation = [scriptblock]::Create($projectContent.Substring($start, $end - $start))
        $kdbxSetup = $projectAst.Find({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Sync-M365DscPipelineCredentialAssets'
        }, $true)
        $kdbxArtifactSetup = [scriptblock]::Create($kdbxSetup.Extent.Text)
        Import-Module PowerShell-Yaml -ErrorAction Stop
    }

    BeforeEach {
        $isolationRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $sourceRoot = Join-Path $isolationRoot 'source'
        $script:GitCommand = Get-Command git
        $pipelineRoot = Join-Path $isolationRoot 'pipeline'
        $originRoot = Join-Path $isolationRoot 'origin.git'
        New-Item -ItemType Directory -Path $sourceRoot -Force | Out-Null
        $actualSourceRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
        foreach ($relativePath in @(
            'pipelines\scripts\PatchMicrosoft365DscAADGroupsSettings.ps1',
            'pipelines\scripts\LegacyDscModuleTasks.ps1',
            '.build\PSResourceRetry.ps1',
            'pipelines\scripts\Start-LocalDscConfiguration.ps1'
        ))
        {
            $destination = Join-Path $sourceRoot $relativePath
            New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $actualSourceRoot $relativePath) -Destination $destination
        }
        Invoke-RepositoryGit -Arguments @('init', '--bare', '--initial-branch=main', $originRoot) | Out-Null
        Invoke-RepositoryGit -Arguments @('clone', $originRoot, $pipelineRoot) | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'config', 'user.name', 'Isolation test') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'config', 'user.email', 'isolation@example.invalid') | Out-Null
        $expectedRemote = 'https://dev.azure.com/test/Test/_git/Pipelines'
    }

    It 'Rejects using the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) or a GitHub checkout for pipeline commits' {
        { Resolve-AzureDevOpsPipelineRepository -Path $sourceRoot -SourceRoot $sourceRoot -ExpectedRemote $expectedRemote } |
            Should -Throw ('*outside the ' + [WildcardPattern]::Escape('[Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)') + '*')
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'remote', 'set-url', 'origin', 'https://github.com/test/pipelines.git') | Out-Null
        { Resolve-AzureDevOpsPipelineRepository -Path $pipelineRoot -SourceRoot $sourceRoot -ExpectedRemote $expectedRemote } |
            Should -Throw '*not a clone of the configured Azure DevOps workload repository*'
    }

    It 'Accepts only the configured Azure DevOps checkout and refuses pre-existing edits' {
        'original' | Set-Content -LiteralPath (Join-Path $pipelineRoot 'README.md')
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'commit', '-m', 'Initial') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'remote', 'set-url', 'origin', 'https://test@dev.azure.com/test/Test/_git/Pipelines') | Out-Null

        Resolve-AzureDevOpsPipelineRepository -Path $pipelineRoot -SourceRoot $sourceRoot -ExpectedRemote $expectedRemote |
            Should -Be $pipelineRoot
        'local-edit' | Set-Content -LiteralPath (Join-Path $pipelineRoot 'README.md')
        { Resolve-AzureDevOpsPipelineRepository -Path $pipelineRoot -SourceRoot $sourceRoot -ExpectedRemote $expectedRemote } |
            Should -Throw '*edits outside local configuration*'
    }

    It 'Adapts and pushes imported pipelines using [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) configuration without changing [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) files' {
        $developmentAzurePath = Join-Path $sourceRoot 'lab\Azure'
        $configurationPath = Join-Path $sourceRoot 'source\Global'
        New-Item -ItemType Directory -Path $developmentAzurePath, $configurationPath -Force | Out-Null
        @{
            Environments = @{
                Dev = @{
                    AzTenantName = 'dev.example.com'; HasExchangeOnline = $false; HasSharePointOnline = $false
                    Identities = @(@{ Name = 'M365DscExportApplication' })
                }
                Test = @{
                    AzTenantName = 'test.example.com'; HasExchangeOnline = $false; HasSharePointOnline = $false
                    Identities = @(@{ Name = 'M365DscExportApplication' })
                }
            }
        } | ConvertTo-Yaml | Set-Content -LiteralPath (Join-Path $configurationPath 'Azure.yml')
        "ProjectName: Workshop`nPersonalAccessToken: <StoredInKdbx>`nBuildAgents:`n  Password: <StoredInKdbx>" |
            Set-Content -LiteralPath (Join-Path $configurationPath 'ProjectSettings.yml')
        $yaml = @'
parameters:
  - name: poolName
    default: OriginalPool
stages:
  - template: environmentMatrixTemplate.yml
'@
        $developmentPipeline = Join-Path $sourceRoot 'pipelines\build.yml'
        New-Item -ItemType Directory -Path (Split-Path $developmentPipeline -Parent) -Force | Out-Null
        $yaml | Set-Content -LiteralPath $developmentPipeline
        $developmentBytes = [IO.File]::ReadAllBytes($developmentPipeline)
        foreach ($relativePath in @('build','export','push','reapply','test','deltaReport') | ForEach-Object { "pipelines\$_.yml" })
        {
            $path = Join-Path $pipelineRoot $relativePath
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            $yaml | Set-Content -LiteralPath $path
        }
        foreach ($relativePath in Get-M365DscPipelineCredentialAssetPaths)
        {
            $path = Join-Path $sourceRoot $relativePath
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            'shared credential asset' | Set-Content -LiteralPath $path
        }
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'commit', '-m', 'Initial pipelines') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'push', '-u', 'origin', 'main') | Out-Null
        $PipelineRepositoryPath = $pipelineRoot
        $PipelineBranch = 'main'
        $sourceRepositoryRoot = $sourceRoot
        $secretBackend = 'Kdbx'
        $customizeWorkload = $true
        $datum = @{ Global = @{ ProjectSettings = @{ AgentPoolName = 'ConfiguredPool' } } }

        & $pipelineAdaptation

        $pipeline = Get-Content -LiteralPath (Join-Path $pipelineRoot 'pipelines\build.yml') -Raw | ConvertFrom-Yaml
        $pipeline.parameters[0].default | Should -Be 'ConfiguredPool'
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($developmentPipeline)) |
            Should -Be ([Convert]::ToBase64String($developmentBytes))
        $localCommit = Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'rev-parse', 'HEAD')
        Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'rev-parse', 'main') | Should -Be $localCommit
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'status', '--porcelain') | Should -BeNullOrEmpty
    }
    It 'Publishes a missing normal delta workflow during bootstrap without replacing an existing imported workflow' -ForEach @(
        @{ Existing = $false }, @{ Existing = $true }
    ) {
        Initialize-TestKdbxArtifactRepositories
        $path = Join-Path $pipelineRoot 'pipelines\deltaReport.yml'
        if ($Existing)
        {
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            'existing imported delta workflow' | Set-Content $path
            Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'add', '--', 'pipelines/deltaReport.yml') | Out-Null
            Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'commit', '-m', 'Imported delta workflow fixture') | Out-Null
        }

        Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRoot -TargetRoot $pipelineRoot -Branch main

        $published = Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'show', 'main:pipelines/deltaReport.yml')
        if ($Existing)
        {
            $published | Should -Be 'existing imported delta workflow'
            Get-Content $path | Should -Be 'existing imported delta workflow'
        }
        else
        {
            (Get-FileHash $path).Hash | Should -Be (Get-FileHash (Join-Path $sourceRoot 'pipelines\deltaReport.yml')).Hash
            $published | Should -Not -BeNullOrEmpty
        }
    }

    It 'Retires only tracked legacy files while publishing shared initialization and preserving normal workflows' {
        Initialize-TestKdbxArtifactRepositories
        $legacyPaths = @('pipelines\Kdbx\export.yml', 'lab\Secrets\Kdbx\PipelineSecrets.psm1')
        foreach ($relativePath in @($legacyPaths) + 'pipelines\export.yml')
        {
            $path = Join-Path $pipelineRoot $relativePath
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            'retained normal workflow or retired legacy content' | Set-Content $path
        }
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'add', '--all') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'commit', '-m', 'Legacy workflow fixture') | Out-Null
        'keep unrelated work' | Set-Content (Join-Path $pipelineRoot 'notes.txt')

        Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRoot -TargetRoot $pipelineRoot -Branch main

        $published = @(Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'ls-tree', '-r', '--name-only', 'main'))
        foreach ($relativePath in $legacyPaths) { $published | Should -Not -Contain $relativePath.Replace('\', '/') }
        $published | Should -Contain 'pipelines/export.yml'
        $published | Should -Contain 'pipelines/credentialInitTemplate.yml'
        $published | Should -Not -Contain 'notes.txt'
        Get-Content (Join-Path $pipelineRoot 'notes.txt') | Should -Be 'keep unrelated work'
    }

    It 'Publishes missing shared credential assets to only the selected branch without copying private bootstrap files or dependency pins' {
        Initialize-TestKdbxArtifactRepositories
        $mainCommit = Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'rev-parse', 'HEAD')
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'checkout', '-b', 'feature/kdbx') | Out-Null
        'keep local configuration' | Set-Content (Join-Path $pipelineRoot 'source\Global\ProjectSettings.yml')
        'keep unrelated work' | Set-Content (Join-Path $pipelineRoot 'notes.txt')

        $sourceRepositoryRoot = $sourceRoot
        $PipelineRepositoryPath = $pipelineRoot
        $PipelineBranch = 'feature/kdbx'
        $secretBackend = 'Kdbx'
        & $kdbxArtifactSetup

        $published = @(Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'ls-tree', '-r', '--name-only', 'feature/kdbx'))
        foreach ($relativePath in Get-M365DscPipelineCredentialAssetPaths)
        {
            $published | Should -Contain $relativePath.Replace('\', '/')
            (Get-FileHash -LiteralPath (Join-Path $pipelineRoot $relativePath)).Hash |
                Should -Be (Get-FileHash -LiteralPath (Join-Path $sourceRoot $relativePath)).Hash
        }
        foreach ($relativePath in @('.local\Secrets\operator.kdbx','lab\Secrets\Kdbx\Store.psm1','lab\Azure\04 Setup Project Settings KDBX.ps1'))
        {
            Test-Path -LiteralPath (Join-Path $pipelineRoot $relativePath) | Should -BeFalse
        }
        Get-Content (Join-Path $pipelineRoot 'build.ps1') | Should -Be 'imported build.ps1'
        Get-Content (Join-Path $pipelineRoot 'RequiredModules.psd1') | Should -Be 'imported RequiredModules.psd1'
        Get-Content (Join-Path $pipelineRoot 'source\Global\ProjectSettings.yml') | Should -Be 'keep local configuration'
        Get-Content (Join-Path $pipelineRoot 'notes.txt') | Should -Be 'keep unrelated work'
        Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'show', 'feature/kdbx:source/Global/ProjectSettings.yml') |
            Should -Be 'imported source\Global\ProjectSettings.yml'
        Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'rev-parse', 'main') | Should -Be $mainCommit
        $overlayCommit = Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'rev-parse', 'HEAD')

        Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRoot -TargetRoot $pipelineRoot -Branch 'feature/kdbx'
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'rev-parse', 'HEAD') | Should -Be $overlayCommit
    }
    It 'Preserves pre-existing <State> changes instead of overwriting or committing them' -ForEach @(
        @{ State = 'tracked artifact' }
        @{ State = 'untracked artifact' }
        @{ State = 'staged unrelated' }
    ) {
        Initialize-TestKdbxArtifactRepositories
        $path = switch ($State)
        {
            'tracked artifact' { Join-Path $pipelineRoot '.build\ConfigDataPreparation.ps1' }
            'untracked artifact' { Join-Path $pipelineRoot 'pipelines\Kdbx\build.yml' }
            'staged unrelated' { Join-Path $pipelineRoot 'README.md' }
        }
        New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
        'operator changes' | Set-Content $path
        if ($State -eq 'staged unrelated') { Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'add', 'README.md') | Out-Null }
        $before = Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'rev-parse', 'HEAD')

        { Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRoot -TargetRoot $pipelineRoot -Branch main } |
            Should -Throw '*Commit or*'

        Get-Content $path | Should -Be 'operator changes'
        Invoke-RepositoryGit -Arguments @('-C', $pipelineRoot, 'rev-parse', 'HEAD') | Should -Be $before
        Test-Path (Join-Path $pipelineRoot 'lab\Secrets\Kdbx\PipelineSecrets.psm1') | Should -BeFalse
    }
    It 'Rejects [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) targets and a branch other than the selected branch before copying worker files' {
        Initialize-TestKdbxArtifactRepositories

        { Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRoot -TargetRoot $sourceRoot -Branch main } |
            Should -Throw ('*outside the ' + [WildcardPattern]::Escape('[Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)') + '*')
        { Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRoot -TargetRoot $pipelineRoot -Branch 'feature/other' } |
            Should -Throw '*selected branch*'

        Test-Path (Join-Path $pipelineRoot 'pipelines\Kdbx') | Should -BeFalse
    }
    It 'Refuses a non-fast-forward push without overwriting remote pipeline content' {
        Initialize-TestKdbxArtifactRepositories
        $peer = Join-Path $isolationRoot 'peer'
        Invoke-RepositoryGit -Arguments @('clone', $originRoot, $peer) | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $peer, 'config', 'user.name', 'Peer') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $peer, 'config', 'user.email', 'peer@example.invalid') | Out-Null
        'remote work' | Set-Content (Join-Path $peer 'README.md')
        Invoke-RepositoryGit -Arguments @('-C', $peer, 'add', 'README.md') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $peer, 'commit', '-m', 'Remote work') | Out-Null
        Invoke-RepositoryGit -Arguments @('-C', $peer, 'push', 'origin', 'main') | Out-Null
        $remoteCommit = Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'rev-parse', 'main')

        { Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRoot -TargetRoot $pipelineRoot -Branch main } |
            Should -Throw '*commit remains local*'

        Invoke-RepositoryGit -Arguments @("--git-dir=$originRoot", 'rev-parse', 'main') | Should -Be $remoteCommit
    }
}

Describe 'Azure DevOps pipeline branch defaults' {
    BeforeAll {
        Import-Module VSTeam -RequiredVersion 7.15.2 -ErrorAction Stop
        $tokens = $null
        $parseErrors = $null
        $projectAst = [Management.Automation.Language.Parser]::ParseFile(
            (Join-Path $PSScriptRoot '..\..\lab\Azure\20 Configure AzDo Project.ps1'),
            [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty
        foreach ($function in $projectAst.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                    $node.Name -in @('Set-AzureDevOpsPipelineDefaultBranch', 'New-AzureDevOpsBranchPipeline')
                }, $true))
        {
            . ([scriptblock]::Create($function.Extent.Text))
        }
    }
    BeforeEach {
        $definition = [pscustomobject]@{
            id = 42
            revision = 3
            repository = [pscustomobject]@{ id = 'pipeline-repository'; defaultBranch = 'refs/heads/main' }
            process = [pscustomobject]@{ type = 2; yamlFilename = 'pipelines/build.yml' }
            variables = @{ PrivateValue = @{ isSecret = $true; value = $null } }
            variableGroups = @(7)
        }
        $script:putBody = $null
        $script:putQuery = $null
        $script:postBody = $null
        Mock Invoke-VSTeamRequest { $definition } -ParameterFilter { $Method -eq 'Get' }
        Mock Invoke-VSTeamRequest {
            $script:putBody = $Body | ConvertFrom-Json
            $script:putQuery = $QueryString
            if ($JSON) { $script:putBody | ConvertTo-Json -Depth 100 }
            else { $script:putBody }
        } -ParameterFilter { $Method -eq 'Put' }
        Mock Invoke-VSTeamRequest {
            $script:postBody = $Body | ConvertFrom-Json
            $script:postBody | Add-Member -NotePropertyName id -NotePropertyValue 42
            if ($JSON) { $script:postBody | ConvertTo-Json -Depth 100 }
            else { $script:postBody }
        } -ParameterFilter { $Method -eq 'Post' }
    }

    It 'Updates existing pipeline defaults while preserving revision, YAML path and secret sources' {
        Set-AzureDevOpsPipelineDefaultBranch -PipelineId 42 -ProjectName 'Test' `
            -RepositoryId 'pipeline-repository' -YamlPath 'pipelines/build.yml' -Branch 'feature/pipelines'

        $script:putBody.repository.defaultBranch | Should -Be 'refs/heads/feature/pipelines'
        $script:putBody.revision | Should -Be 3
        $script:putBody.process.yamlFilename | Should -Be 'pipelines/build.yml'
        $script:putBody.variables.PrivateValue.isSecret | Should -BeTrue
        $script:putBody.variableGroups | Should -Be @(7)
        $script:putQuery.secretsSourceDefinitionId | Should -Be 42
        $script:putQuery.secretsSourceDefinitionRevision | Should -Be 3
        Should -Invoke Invoke-VSTeamRequest -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Put' -and -not $JSON -and $Body -is [string]
        }
    }

    It 'Does not update an existing pipeline already using the selected branch' {
        Set-AzureDevOpsPipelineDefaultBranch -PipelineId 42 -ProjectName 'Test' `
            -RepositoryId 'pipeline-repository' -YamlPath 'pipelines/build.yml' -Branch 'main'

        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Put' }
    }

    It 'Migrates the exact legacy YAML path while retaining the pipeline ID and secret sources' {
        $definition.process.yamlFilename = 'pipelines/Kdbx/build.yml'
        Set-AzureDevOpsPipelineDefaultBranch -PipelineId 42 -ProjectName Test `
            -RepositoryId pipeline-repository -YamlPath 'pipelines/build.yml' -Branch main `
            -PreviousYamlPath 'pipelines/Kdbx/build.yml'
        $script:putBody.id | Should -Be 42
        $script:putBody.process.yamlFilename | Should -Be 'pipelines/build.yml'
        $script:putBody.variableGroups | Should -Be @(7)
        $script:putQuery.secretsSourceDefinitionRevision | Should -Be 3
    }

    It 'Refuses to change a pipeline associated with a different repository' {
        { Set-AzureDevOpsPipelineDefaultBranch -PipelineId 42 -ProjectName 'Test' `
                -RepositoryId 'different-repository' -YamlPath 'pipelines/build.yml' -Branch 'feature/pipelines' } |
            Should -Throw '*does not have the expected repository*'

        Should -Invoke Invoke-VSTeamRequest -Times 0 -Exactly -ParameterFilter { $Method -eq 'Put' }
    }

    It 'Creates a YAML pipeline directly on the selected branch for <YamlPath>' -ForEach @(
        @{ YamlPath = 'pipelines/build.yml' }
        @{ YamlPath = 'pipelines/Kdbx/build.yml' }
    ) {
        New-AzureDevOpsBranchPipeline -Name 'M365DSC build' -ProjectName 'Test' `
            -RepositoryId 'pipeline-repository' -RepositoryName 'Pipelines' `
            -YamlPath $YamlPath -Branch 'feature/pipelines' -QueueId 12

        $script:postBody.repository.defaultBranch | Should -Be 'refs/heads/feature/pipelines'
        $script:postBody.repository.type | Should -Be 'TfsGit'
        $script:postBody.process.type | Should -Be 2
        $script:postBody.process.yamlFilename | Should -Be $YamlPath
        $script:postBody.queue.id | Should -Be 12
        Should -Invoke Invoke-VSTeamRequest -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Post' -and $Area -eq 'build' -and $Resource -eq 'definitions' -and
            -not $JSON -and $Body -is [string]
        }
    }

    It 'Fails if Azure DevOps does not confirm the selected default branch' {
        Mock Invoke-VSTeamRequest { $definition } -ParameterFilter { $Method -eq 'Post' }

        { New-AzureDevOpsBranchPipeline -Name 'M365DSC build' -ProjectName 'Test' `
                -RepositoryId 'pipeline-repository' -RepositoryName 'Pipelines' `
                -YamlPath 'pipelines/build.yml' -Branch 'feature/pipelines' -QueueId 12 } |
            Should -Throw '*did not confirm pipeline*'
    }
}

Describe 'Azure DevOps clone refresh approval' {
    BeforeEach {
        $previousSecretBackend = $env:M365DSC_SECRET_BACKEND
        $env:M365DSC_SECRET_BACKEND = 'Kdbx'
    }
    AfterEach {
        $env:M365DSC_SECRET_BACKEND = $previousSecretBackend
    }
    It 'Accepts the real <Backend> checkout and committed revision without parsing pipeline YAML as PowerShell' -TestCases @(
        @{ Backend = 'Kdbx' }
    ) {
        param($Backend)
        $env:M365DSC_SECRET_BACKEND = $Backend
        $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
        $script:GitCommand = Get-Command git -ErrorAction Stop
        Get-ImportedAzureScriptIssues -RepositoryPath $repositoryRoot | Should -BeNullOrEmpty
        Get-ImportedAzureScriptIssues -RepositoryPath $repositoryRoot -Revision HEAD | Should -BeNullOrEmpty
    }
    It 'Still rejects a shared pipeline missing its required parameters' {
        $env:M365DSC_SECRET_BACKEND = 'Kdbx'
        $repositoryRoot = (Resolve-Path "$PSScriptRoot\..\..").Path
        Mock Get-Content { 'trigger: none' } -ParameterFilter { $LiteralPath -like '*pipelines\build.yml' }
        $issues = @(Get-ImportedAzureScriptIssues -RepositoryPath $repositoryRoot)
        $issues.Count | Should -Be 1
        $issues[0] | Should -Match 'Shared pipeline parameters'
        $issues[0] | Should -Not -Match 'PowerShell parse errors'
    }
    It 'Detects when a checkout is missing the current provisioning scripts' {
        $issues = @(Get-ImportedAzureScriptIssues -RepositoryPath $TestDrive)

        $issues.Count | Should -Be 9
        $issues[0] | Should -Match 'lab\\Azure\\00 Prep.ps1'
        $issues[6] | Should -Match 'build.yaml'
        $issues[7] | Should -Match 'build.ps1'
    }

    It 'Accepts a checkout containing all required scripts and parameters' {
        $scriptDefinitions = @(
            @{ Path = 'lab\Azure\00 Prep.ps1'; Parameter = 'ProjectName' }
            @{ Path = 'lab\Azure\30 Create Agent VMs.ps1'; Parameter = 'BuildAgentPassword' }
            @{ Path = 'lab\Azure\31 Agent Setup.ps1'; Parameter = 'EnvironmentName' }
        )
        foreach ($scriptDefinition in $scriptDefinitions)
        {
            $scriptPath = Join-Path -Path $TestDrive -ChildPath $scriptDefinition.Path
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $scriptPath -Parent) -Force
            "param([string]`$$($scriptDefinition.Parameter))" |
                Set-Content -LiteralPath $scriptPath
        }
        foreach ($entry in @(
            @{ Path = 'lab\Secrets\SecretBackend.psm1'; Content = 'function Get-M365DscProjectSecrets { param([object]$Datum) }' }
            @{ Path = 'lab\Secrets\Kdbx\Store.psm1'; Content = 'function Open-M365DscSecretStore { }' }
            @{ Path = 'lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1'; Content = 'param([string[]]$EnvironmentName)' }
        ))
        {
            $path = Join-Path $TestDrive $entry.Path
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            $entry.Content | Set-Content -LiteralPath $path
        }

        "  azureinit:`r`n    - test7`r`n    - LoadDatumConfigData`r`n    - ConfigDataPreparation" |
            Set-Content -LiteralPath (Join-Path -Path $TestDrive -ChildPath 'build.yaml')
        New-Item -ItemType Directory -Path (Join-Path $TestDrive 'pipelines') -Force | Out-Null
        'parameters: []' | Set-Content -LiteralPath (Join-Path $TestDrive 'pipelines\build.yml')
        @'
        $buildResult = @{}
        Invoke-Build @PSBoundParameters -Task $Tasks -File $MyInvocation.MyCommand.Path -Result $buildResult
        if ($buildResult.Value.Error) { throw $buildResult.Value.Error }
'@ | Set-Content -LiteralPath (Join-Path -Path $TestDrive -ChildPath 'build.ps1')

        Get-ImportedAzureScriptIssues -RepositoryPath $TestDrive | Should -BeNullOrEmpty
    }

    It 'Requires affirmative approval before refreshing an outdated clone' {
        Mock Read-Host { 'n' }
        Confirm-AzureDevOpsCloneRefresh -Upstream 'origin/main' -Behind 43 -Ahead 0 |
            Should -BeFalse

        Mock Read-Host { 'yes' }
        Confirm-AzureDevOpsCloneRefresh -Upstream 'origin/main' -Behind 43 -Ahead 0 |
            Should -BeTrue
    }

    It 'Refreshes tracked files after approval while preserving local configuration' {
        $testRoot = Join-Path -Path $TestDrive -ChildPath 'clone-refresh'
        $originPath = Join-Path -Path $testRoot -ChildPath 'origin.git'
        $seedPath = Join-Path -Path $testRoot -ChildPath 'seed'
        $clonePath = Join-Path -Path $testRoot -ChildPath 'clone'
        $null = New-Item -ItemType Directory -Path $testRoot -Force

        git init --bare $originPath | Out-Null
        git init $seedPath | Out-Null
        git -C $seedPath checkout -b main | Out-Null
        git -C $seedPath config user.name 'Bootstrap test'
        git -C $seedPath config user.email 'bootstrap-test@example.invalid'

        foreach ($relativePath in @('source\Global\ProjectSettings.yml', 'source\Global\Azure.yml'))
        {
            $filePath = Join-Path -Path $seedPath -ChildPath $relativePath
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $filePath -Parent) -Force
            Set-Content -LiteralPath $filePath -Value 'remote-config-v1'
        }
        Set-Content -LiteralPath (Join-Path -Path $seedPath -ChildPath 'README.md') -Value 'remote-v1'
        git -C $seedPath add --all
        git -C $seedPath commit -m 'Initial repository' | Out-Null
        git -C $seedPath remote add origin $originPath
        git -C $seedPath push -u origin main | Out-Null
        git clone --branch main $originPath $clonePath | Out-Null

        Set-Content -LiteralPath (Join-Path -Path $clonePath -ChildPath 'source\Global\ProjectSettings.yml') -Value 'local-project-settings'
        Set-Content -LiteralPath (Join-Path -Path $clonePath -ChildPath 'source\Global\Azure.yml') -Value 'local-azure-settings'
        Set-Content -LiteralPath (Join-Path -Path $clonePath -ChildPath 'README.md') -Value 'local-code-change'

        $scriptDefinitions = @(
            @{ Path = 'lab\Azure\00 Prep.ps1'; Parameter = 'ProjectName' }
            @{ Path = 'lab\Azure\30 Create Agent VMs.ps1'; Parameter = 'BuildAgentPassword' }
            @{ Path = 'lab\Azure\31 Agent Setup.ps1'; Parameter = 'EnvironmentName' }
        )
        foreach ($scriptDefinition in $scriptDefinitions)
        {
            $scriptPath = Join-Path -Path $seedPath -ChildPath $scriptDefinition.Path
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $scriptPath -Parent) -Force
            "param([string]`$$($scriptDefinition.Parameter))" |
                Set-Content -LiteralPath $scriptPath
        }
        foreach ($entry in @(
            @{ Path = 'lab\Secrets\SecretBackend.psm1'; Content = 'function Get-M365DscProjectSecrets { param([object]$Datum) }' }
            @{ Path = 'lab\Secrets\Kdbx\Store.psm1'; Content = 'function Open-M365DscSecretStore { }' }
            @{ Path = 'lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1'; Content = 'param([string[]]$EnvironmentName)' }
        ))
        {
            $path = Join-Path $seedPath $entry.Path
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            $entry.Content | Set-Content -LiteralPath $path
        }
        "  azureinit:`r`n    - test7`r`n    - LoadDatumConfigData`r`n    - ConfigDataPreparation" |
            Set-Content -LiteralPath (Join-Path -Path $seedPath -ChildPath 'build.yaml')
        New-Item -ItemType Directory -Path (Join-Path $seedPath 'pipelines') -Force | Out-Null
        'parameters: []' | Set-Content -LiteralPath (Join-Path $seedPath 'pipelines\build.yml')
        @'
$buildResult = @{}
Invoke-Build @PSBoundParameters -Task $Tasks -File $MyInvocation.MyCommand.Path -Result $buildResult
if ($buildResult.Value.Error) { throw $buildResult.Value.Error }
'@ | Set-Content -LiteralPath (Join-Path -Path $seedPath -ChildPath 'build.ps1')
        Set-Content -LiteralPath (Join-Path -Path $seedPath -ChildPath 'README.md') -Value 'remote-v2'
        foreach ($relativePath in @('source\Global\ProjectSettings.yml', 'source\Global\Azure.yml'))
        {
            Set-Content -LiteralPath (Join-Path -Path $seedPath -ChildPath $relativePath) -Value 'remote-config-v2'
        }
        git -C $seedPath add --all
        git -C $seedPath commit -m 'Add current Azure scripts' | Out-Null
        git -C $seedPath push origin main | Out-Null

        $script:GitCommand = Get-Command -Name git
        $oldCommit = git -C $clonePath rev-parse HEAD
        Mock Read-Host { 'n' }
        {
            Update-OutdatedAzureDevOpsClone `
                -RepositoryPath $clonePath `
                -AuthorizationHeader 'AUTHORIZATION: Basic dGVzdA==' `
                -BackupRoot (Join-Path -Path $testRoot -ChildPath 'backups')
        } | Should -Throw 'The local clone was not changed*'
        (git -C $clonePath rev-parse HEAD) | Should -Be $oldCommit

        Mock Read-Host { 'y' }
        Update-OutdatedAzureDevOpsClone `
            -RepositoryPath $clonePath `
            -AuthorizationHeader 'AUTHORIZATION: Basic dGVzdA==' `
            -BackupRoot (Join-Path -Path $testRoot -ChildPath 'backups')

        (Get-Content -LiteralPath (Join-Path -Path $clonePath -ChildPath 'README.md') -Raw).Trim() |
            Should -Be 'remote-v2'
        (Get-Content -LiteralPath (Join-Path -Path $clonePath -ChildPath 'source\Global\ProjectSettings.yml') -Raw).Trim() |
            Should -Be 'local-project-settings'
        (Get-Content -LiteralPath (Join-Path -Path $clonePath -ChildPath 'source\Global\Azure.yml') -Raw).Trim() |
            Should -Be 'local-azure-settings'
        Get-ImportedAzureScriptIssues -RepositoryPath $clonePath | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath (Join-Path -Path $testRoot -ChildPath 'backups') -Directory -ErrorAction SilentlyContinue).Count |
            Should -Be 0
    }
}
