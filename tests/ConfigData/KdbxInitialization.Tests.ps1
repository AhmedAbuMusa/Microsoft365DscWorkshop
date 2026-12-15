BeforeAll {
    $env:PSModulePath += [IO.Path]::PathSeparator + (Join-Path $PSScriptRoot '..\..\output\RequiredModules')
    Import-Module powershell-yaml -ErrorAction Stop
    Import-Module $PSScriptRoot\..\..\lab\Secrets\Kdbx\Store.psm1 -Force
    $initializer = "$PSScriptRoot\..\..\lab\Azure\04 Setup Project Settings KDBX.ps1"
}
Describe 'KDBX initialization from available project YAML settings' {
    BeforeEach {
        $previousStorePath = $env:M365DSC_SECRET_STORE
        $configPath = Join-Path $TestDrive 'ProjectSettings.yml'
        $databasePath = Join-Path $TestDrive 'operator.kdbx'
        $config = @{
            OrganizationName = 'synthetic-org'; ProjectName = 'synthetic-project'
            RepositoryName = 'synthetic-repo'; GitHubRepositoryUrl = 'https://github.com/example/workshop.git'
            LocalPath = 'C:\SyntheticTarget'; GitUserName = 'Synthetic Workshop'; GitUserEmail = 'workshop@example.invalid'
            AgentPoolName = 'synthetic-pool'; NumbertOfBuildAgents = 5
            PersonalAccessToken = 'must-not-use-yaml-pat'
            BuildAgents = @{ UserName = 'worker'; AzureLocation = 'synthetic-region'; AzureRoleSize = 'synthetic-size' }
        }
        $capture = @{}
        Mock Import-Module {} -ParameterFilter { $Name -like '*Store.psm1' }
        Mock Import-Module {}
        Mock Open-M365DscSecretStore { $env:M365DSC_SECRET_STORE = $Path }
        Mock Test-M365DscSecret { $false }
        Mock Move-M365DscKdbxEnvironmentConfiguration {}
        Mock Get-M365DscKdbxProjectCredentials {
            @{ PersonalAccessToken = 'synthetic-saved-pat'; BuildAgents = @{ Password = 'Synthetic-Saved-Password-123!' } }
        }
        Mock Set-M365DscSecretJson {
            $capture.Settings = $Value | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable
        }
        Mock Read-Host {
            if ($AsSecureString) {
                $text = if ($Prompt -like '*PAT*') { 'synthetic-prompt-pat' } else { 'Synthetic-Long-Password-123!' }
                return ConvertTo-SecureString $text -AsPlainText -Force
            }
            throw "Unexpected settings prompt: $Prompt"
        }
        Mock Invoke-RestMethod {}
    }
    AfterEach {
        $env:M365DSC_SECRET_STORE = $previousStorePath
    }
    It 'Uses YAML configuration for PAT validation and saves only credentials' {
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        $before = Get-Content -LiteralPath $configPath -Raw
        & $initializer -Path $databasePath -ProjectSettingsPath $configPath -RetainPasswordForSession
        @($capture.Settings.Keys) | Should -HaveCount 2
        @($capture.Settings.BuildAgents.Keys) | Should -HaveCount 1
        $capture.Settings.BuildAgents.Password | Should -Be 'Synthetic-Long-Password-123!'
        $capture.Settings.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
        Should -Invoke Read-Host -Times 0 -ParameterFilter { -not $AsSecureString }
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like '*PAT*' -and $AsSecureString }
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Worker VM administrator password' -and $AsSecureString }
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
            $Uri -eq 'https://dev.azure.com/synthetic-org/_apis/projects?api-version=7.1'
        }
        $savedConfiguration = Get-Content -LiteralPath $configPath -Raw
        $savedConfiguration.Substring($savedConfiguration.IndexOf("`n") + 1) | Should -Be $before
        $savedStorePath = ($savedConfiguration | ConvertFrom-Yaml).SecretStorePath
        [IO.Path]::GetFullPath($savedStorePath, [IO.Path]::GetFullPath("$PSScriptRoot\..\..")) |
            Should -Be $databasePath
        Should -Invoke Set-M365DscSecretJson -Times 2 -Exactly
        Should -Invoke Open-M365DscSecretStore -Times 1 -Exactly -ParameterFilter {
            $Create -and -not $Password -and $RetainPasswordForSession
        }
        Should -Invoke Move-M365DscKdbxEnvironmentConfiguration -Times 1 -Exactly -ParameterFilter {
            [IO.Path]::GetFullPath($Path) -eq [IO.Path]::GetFullPath("$PSScriptRoot\..\..\source\Global\Azure.yml")
        }
    }
    It 'Rejects missing or placeholder non-secret settings without prompting for private replacements' {
        $config.ProjectName = '<ProjectName>'
        $config.BuildAgents.Remove('AzureLocation')
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        { & $initializer -Path $databasePath -ProjectSettingsPath $configPath } | Should -Throw '*ProjectName*non-secret*'
        Should -Invoke Set-M365DscSecretJson -Times 0
        Should -Invoke Read-Host -Times 0 -ParameterFilter { -not $AsSecureString -or $Prompt -like '*PAT*' }
    }
    It 'Reuses a configured VM password without storing its worker configuration' {
        $config.BuildAgents.Password = 'Synthetic-Configured-Password-123!'
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        & $initializer -Path $databasePath -ProjectSettingsPath $configPath
        $capture.Settings.BuildAgents.Password | Should -Be 'Synthetic-Configured-Password-123!'
        @($capture.Settings.BuildAgents.Keys) | Should -HaveCount 1
        Should -Invoke Read-Host -Times 0 -ParameterFilter { $Prompt -eq 'Worker VM administrator password' }
    }
    It 'Migrates existing records against current YAML without asking for credentials again' {
        Mock Test-M365DscSecret { $true }
        Set-Content -LiteralPath $databasePath -Value 'synthetic-test-placeholder'
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        $azurePath = Join-Path $TestDrive 'Azure.yml'
        & $initializer -Path $databasePath -ProjectSettingsPath $configPath -AzureSettingsPath $azurePath
        Should -Invoke Read-Host -Times 0 -ParameterFilter { $Prompt -like '*PAT*' -or $Prompt -like '*Worker*' -or -not $AsSecureString }
        Should -Invoke Set-M365DscSecretJson -Times 0
        Should -Invoke Open-M365DscSecretStore -Times 1 -Exactly -ParameterFilter { -not $Create -and -not $Password }
        Should -Invoke Move-M365DscKdbxEnvironmentConfiguration -Times 1 -Exactly -ParameterFilter { $Path -eq $azurePath }
        Should -Invoke Get-M365DscKdbxProjectCredentials -Times 1 -Exactly
    }
    It 'Rejects an invalid configured agent count rather than silently using a default' {
        $config.NumbertOfBuildAgents = -1
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        { & $initializer -Path $databasePath -ProjectSettingsPath $configPath } | Should -Throw '*positive integer*'
        Should -Invoke Set-M365DscSecretJson -Times 0
    }
    It 'Requires worker configuration in YAML rather than collecting it for KDBX' {
        $config.Remove('BuildAgents')
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        { & $initializer -Path $databasePath -ProjectSettingsPath $configPath } | Should -Throw '*BuildAgents.UserName*non-secret*'
        Should -Invoke Read-Host -Times 0 -ParameterFilter { -not $AsSecureString }
        Should -Invoke Set-M365DscSecretJson -Times 0
    }
    It 'Retries only the invalid VM password while retaining the validated PAT and displaying concrete rules' {
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        $answers = [Collections.Generic.Queue[string]]::new()
        foreach ($value in 'Short-1!','abcdefghijkl12','Synthetic-Valid-Password-123!') { $answers.Enqueue($value) }
        Mock Read-Host { ConvertTo-SecureString ($answers.Dequeue()) -AsPlainText -Force } -ParameterFilter {
            $Prompt -eq 'Worker VM administrator password' -and $AsSecureString
        }
        Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        $promptMessages = [Collections.Generic.List[string]]::new()
        Mock Write-Host { $promptMessages.Add([string]$Object) }
        Mock Write-Warning {}
        & $initializer -Path $databasePath -ProjectSettingsPath $configPath
        $capture.Settings.BuildAgents.Password | Should -Be 'Synthetic-Valid-Password-123!'
        $capture.Settings.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
        Should -Invoke Read-Host -Times 3 -Exactly -ParameterFilter { $Prompt -eq 'Worker VM administrator password' -and $AsSecureString }
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like '*PAT*' -and $AsSecureString }
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
        ($promptMessages -join "`n") | Should -Match '12 characters.*uppercase.*lowercase.*digits.*symbols'
        ($promptMessages -join "`n") | Should -Not -Match 'Short-1!|abcdefghijkl12|Synthetic-Valid-Password-123!'
    }
    It 'Saves the validated PAT before the VM prompt and retains it when that prompt is cancelled' {
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        Mock Read-Host {
            $capture.Settings.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
            ConvertTo-SecureString 'Short-1!' -AsPlainText -Force
        } -ParameterFilter { $Prompt -eq 'Worker VM administrator password' }
        Mock Read-Host { '2' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        { & $initializer -Path $databasePath -ProjectSettingsPath $configPath } | Should -Throw '*Input cancelled*'
        Should -Invoke Set-M365DscSecretJson -Times 1 -Exactly
        $capture.Settings.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
        $capture.Settings.BuildAgents.Password | Should -BeNullOrEmpty
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like '*PAT*' -and $AsSecureString }

        Mock Test-M365DscSecret { $true }
        Mock Get-M365DscKdbxProjectCredentials { $capture.Settings | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable }
        Mock Read-Host { ConvertTo-SecureString 'Synthetic-Restart-Password-123!' -AsPlainText -Force } -ParameterFilter { $Prompt -eq 'Worker VM administrator password' }
        & $initializer -Path $databasePath -ProjectSettingsPath $configPath
        $capture.Settings.BuildAgents.Password | Should -Be 'Synthetic-Restart-Password-123!'
        $capture.Settings.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like '*PAT*' -and $AsSecureString }
        Should -Invoke Set-M365DscSecretJson -Times 2 -Exactly
    }
    It 'Retries a rejected PAT before asking for a VM password or saving credentials' {
        $config | ConvertTo-Yaml | Set-Content -LiteralPath $configPath
        $answers = [Collections.Generic.Queue[string]]::new()
        $answers.Enqueue('synthetic-expired-pat')
        $answers.Enqueue('synthetic-prompt-pat')
        Mock Read-Host { ConvertTo-SecureString ($answers.Dequeue()) -AsPlainText -Force } -ParameterFilter { $Prompt -like '*PAT*' }
        Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        Mock Invoke-RestMethod {
            $token = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Headers.Authorization.Substring(6)))
            if ($token -eq ':synthetic-expired-pat') {
                Should -Invoke Set-M365DscSecretJson -Times 0
                throw [Net.Http.HttpRequestException]::new('Synthetic unauthorized response', $null, [Net.HttpStatusCode]::Unauthorized)
            }
        }
        & $initializer -Path $databasePath -ProjectSettingsPath $configPath
        $capture.Settings.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
        Should -Invoke Invoke-RestMethod -Times 2 -Exactly
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Worker VM administrator password' }
    }
    It 'Uses the saved YAML database path in a new session and remembers the newly selected repo-relative path' {
        $config.SecretStorePath = '.local\Secrets-previous\operator.kdbx'
        $config | ConvertTo-Yaml | Set-Content $configPath
        $env:M365DSC_SECRET_STORE = $null
        $expectedPrevious = Resolve-M365DscKdbxPath -Path $config.SecretStorePath
        $selected = Resolve-M365DscKdbxPath -Path '.local\Secrets-selected\operator.kdbx'
        Mock Open-M365DscSecretStore { $env:M365DSC_SECRET_STORE = $selected }
        Mock Test-M365DscSecret { $true }

        & $initializer -ProjectSettingsPath $configPath

        Should -Invoke Open-M365DscSecretStore -Times 1 -Exactly -ParameterFilter { $Path -eq $expectedPrevious }
        (Get-Content $configPath -Raw | ConvertFrom-Yaml).SecretStorePath | Should -Be '.local\Secrets-selected\operator.kdbx'
        Should -Invoke Read-Host -Times 0
    }
    It 'Resumes a password-only record by requesting just the missing PAT' {
        $config | ConvertTo-Yaml | Set-Content $configPath
        Mock Test-M365DscSecret { $true }
        Mock Get-M365DscKdbxProjectCredentials { @{ BuildAgents = @{ Password = 'Synthetic-Saved-Password-123!' } } }

        & $initializer -Path $databasePath -ProjectSettingsPath $configPath

        $capture.Settings.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
        $capture.Settings.BuildAgents.Password | Should -Be 'Synthetic-Saved-Password-123!'
        Should -Invoke Read-Host -Times 0 -ParameterFilter { $Prompt -eq 'Worker VM administrator password' }
        Should -Invoke Set-M365DscSecretJson -Times 1 -Exactly
    }
    It 'Stops before collecting the VM password if immediate PAT persistence fails' {
        $config | ConvertTo-Yaml | Set-Content $configPath
        Mock Set-M365DscSecretJson { throw 'Synthetic database save failure' }

        { & $initializer -Path $databasePath -ProjectSettingsPath $configPath } | Should -Throw 'Synthetic database save failure'

        Should -Invoke Read-Host -Times 0 -ParameterFilter { $Prompt -eq 'Worker VM administrator password' }
    }
    It 'Persists the PAT in a real encrypted database across cancellation, close, and restart without another PAT prompt' {
        $config | ConvertTo-Yaml | Set-Content $configPath
        $databasePath = Join-Path $TestDrive 'real-store\operator.kdbx'
        $storeModule = Get-Module Store
        $passphrase = ConvertTo-SecureString 'Synthetic-Database-Passphrase-123!' -AsPlainText -Force
        Mock Open-M365DscSecretStore {
            param($Path, $Create)
            & $storeModule {
                param($DatabasePath, $Key, $CreateNew)
                Open-M365DscSecretStore -Path $DatabasePath -Password $Key -Create:$CreateNew
            } $Path $passphrase ([bool]$Create)
        }
        Mock Set-M365DscSecretJson {
            param($Name, $Value)
            & $storeModule { param($RecordName, $Record) Set-M365DscSecretJson -Name $RecordName -Value $Record } $Name $Value
        }
        Mock Test-M365DscSecret {
            param($Name)
            & $storeModule { param($RecordName) Test-M365DscSecret -Name $RecordName } $Name
        }
        Mock Get-M365DscKdbxProjectCredentials { & $storeModule { Get-M365DscKdbxProjectCredentials } }
        Mock Read-Host { throw [OperationCanceledException]::new('Input cancelled by the synthetic test.') } -ParameterFilter {
            $Prompt -eq 'Worker VM administrator password'
        }
        try {
            { & $initializer -Path $databasePath -ProjectSettingsPath $configPath } | Should -Throw '*Input cancelled*'
            Close-M365DscSecretStore
            $env:M365DSC_SECRET_STORE = $null
            Mock Read-Host { ConvertTo-SecureString 'Synthetic-Restart-Password-123!' -AsPlainText -Force } -ParameterFilter {
                $Prompt -eq 'Worker VM administrator password'
            }
            & $initializer -ProjectSettingsPath $configPath
            Close-M365DscSecretStore
            & $storeModule { param($DatabasePath, $Key) Open-M365DscSecretStore -Path $DatabasePath -Password $Key } $databasePath $passphrase

            $saved = & $storeModule { Get-M365DscKdbxProjectCredentials }
            $saved.PersonalAccessToken | Should -Be 'synthetic-prompt-pat'
            $saved.BuildAgents.Password | Should -Be 'Synthetic-Restart-Password-123!'
            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like '*PAT*' -and $AsSecureString }
            [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($databasePath)) |
                Should -Not -Match 'synthetic-prompt-pat|Synthetic-Restart-Password-123!'
        } finally {
            Close-M365DscSecretStore
            $passphrase.Dispose()
        }
    }
}
