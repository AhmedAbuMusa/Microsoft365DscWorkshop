BeforeAll {
    Import-Module $PSScriptRoot\..\..\lab\Secrets\Kdbx\Store.psm1 -Force
}
Describe 'Separate KDBX operator storage' {
    BeforeEach {
        $path = Join-Path $TestDrive "$([Guid]::NewGuid().ToString('N'))\operator.kdbx"
        $password = ConvertTo-SecureString 'synthetic-long-passphrase' -AsPlainText -Force
        $previousPath = $env:M365DSC_SECRET_STORE
    }
    AfterEach {
        Close-M365DscSecretStore
        $password.Dispose()
        $env:M365DSC_SECRET_STORE = $previousPath
    }
    It 'Opens a copied encrypted database with only the password, rejects a wrong password and coexists with Azure modules' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $value = ConvertTo-SecureString 'synthetic-secret-value' -AsPlainText -Force
        try { Set-M365DscSecret -Name 'test' -Value $value } finally { $value.Dispose() }
        $deployment = Get-M365DscDeploymentId
        $versions = Import-PowerShellDataFile $PSScriptRoot\..\..\RequiredModules.psd1
        $moduleRoot = Join-Path $PSScriptRoot '..\..\output\RequiredModules'
        foreach ($name in 'Az.Resources','Az.KeyVault') {
            Import-Module (Join-Path $moduleRoot "$name\$($versions[$name])\$name.psd1") -ErrorAction Stop
        }
        Close-M365DscSecretStore
        $copy = Join-Path $TestDrive 'copy\operator.kdbx'
        $null = New-Item (Split-Path $copy) -ItemType Directory
        Copy-Item -LiteralPath $path -Destination $copy
        $wrong = ConvertTo-SecureString 'wrong-synthetic-password' -AsPlainText -Force
        try { { Open-M365DscSecretStore -Path $copy -Password $wrong } | Should -Throw '*Could not open*' }
        finally { $wrong.Dispose() }
        Open-M365DscSecretStore -Path $copy -Password $password
        Get-M365DscDeploymentId | Should -Be $deployment
        $restored = Get-M365DscSecret -Name 'test'
        try { [Net.NetworkCredential]::new('', $restored).Password | Should -Be 'synthetic-secret-value' }
        finally { $restored.Dispose() }
        [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes($copy)) | Should -Not -Match 'synthetic-secret-value'
    }
    It 'Rejects Git checkout paths without creating any database' {
        { Open-M365DscSecretStore -Path "$PSScriptRoot\operator.kdbx" -Password $password -Create } |
            Should -Throw '*outside every Git checkout*'
    }
    It 'Retries incorrect and empty interactive passphrases without changing the saved database' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $deploymentId = Get-M365DscDeploymentId
        Close-M365DscSecretStore
        $hash = (Get-FileHash -LiteralPath $path).Hash
        $answers = [Collections.Generic.Queue[securestring]]::new()
        $answers.Enqueue((ConvertTo-SecureString 'synthetic-incorrect' -AsPlainText -Force))
        $answers.Enqueue([securestring]::new())
        $answers.Enqueue($password.Copy())
        Mock Read-Host -ModuleName Store { $answers.Dequeue() }
        Mock Write-Warning -ModuleName Store {}
        Open-M365DscSecretStore -Path $path
        Get-M365DscDeploymentId | Should -Be $deploymentId
        (Get-FileHash -LiteralPath $path).Hash | Should -Be $hash
        Should -Invoke Read-Host -ModuleName Store -Times 3 -Exactly -ParameterFilter { $AsSecureString }
        Should -Invoke Write-Warning -ModuleName Store -Times 2 -Exactly -ParameterFilter { $Message -like '*Ctrl+C*' }
    }
    It 'Does not prompt again for a locked database or an explicit incorrect password' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Close-M365DscSecretStore
        Mock Read-Host -ModuleName Store { $password.Copy() }
        $lock = [IO.File]::Open("$path.lock", [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { { Open-M365DscSecretStore -Path $path } | Should -Throw '*Could not open*' }
        finally { $lock.Dispose() }
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly
        $wrong = ConvertTo-SecureString 'synthetic-incorrect' -AsPlainText -Force
        try { { Open-M365DscSecretStore -Path $path -Password $wrong } | Should -Throw '*Could not open*' }
        finally { $wrong.Dispose() }
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly
    }
    It 'Hydrates only credentials and reads environment metadata from YAML-backed Datum without Key Vault access' {
        Import-Module $PSScriptRoot\..\..\lab\Secrets\SecretBackend.psm1 -Force
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecretJson -Name ProjectSettings -Value @{
            SecretStorage = 'Kdbx'; OrganizationName = 'synthetic-org'; ProjectName = 'synthetic-project'
            RepositoryName = 'synthetic-repo'; LocalPath = 'C:\SyntheticTarget'; AgentPoolName = 'synthetic-pool'
            PersonalAccessToken = 'synthetic-pat'; BuildAgents = @{ Password = 'synthetic-password' }
        }
        $datum = @{ Global = @{
            ProjectSettings = @{ SecretStorage = 'Kdbx'; BuildAgents = @{ UserName = 'yaml-worker' } }
            Azure = @{ Environments = @{ Dev = @{
                AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'synthetic-tenant'
                AzSubscriptionId = 'synthetic-subscription'; HasExchangeOnline = $false
                Identities = @(@{ Name = 'M365DscSetupApplication'; ApplicationId = 'synthetic-app'; CertificateThumbprint = 'synthetic-thumbprint' })
            } } }
        } }
        $oldBackend = $env:M365DSC_SECRET_BACKEND
        $env:M365DSC_SECRET_BACKEND = 'Kdbx'
        try {
            $hydrated = Get-M365DscProjectSecrets -Datum $datum
            $hydrated.Global.ProjectSettings.PersonalAccessToken | Should -Be 'synthetic-pat'
            $hydrated.Global.ProjectSettings.BuildAgents.UserName | Should -Be 'yaml-worker'
            $hydrated = Update-M365DscEnvironmentMetadata -Datum $datum -ProjectName 'ignored-public-placeholder' -EnvironmentName Dev
            $hydrated.Global.Azure.Environments.Dev.AzTenantId | Should -Be 'synthetic-tenant'
            $hydrated.Global.Azure.Environments.Dev.HasExchangeOnline | Should -BeFalse
            $hydrated.Global.Azure.Environments.Dev.Remove('AzTenantId')
            { Update-M365DscEnvironmentMetadata -Datum $datum -ProjectName synthetic -EnvironmentName Dev } |
                Should -Throw '*missing metadata in Azure.yml*'
        } finally { $env:M365DSC_SECRET_BACKEND = $oldBackend }
    }
    It 'Rolls back unsaved values when encrypted atomic persistence fails' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Mock -ModuleName Store Save-KdbxStore { throw 'Synthetic persistence failure' }
        $value = ConvertTo-SecureString 'synthetic-only' -AsPlainText -Force
        try { { Set-M365DscSecret -Name 'unsaved' -Value $value } | Should -Throw '*persistence failure*' }
        finally { $value.Dispose() }
        Test-M365DscSecret -Name 'unsaved' | Should -BeFalse
    }
    It 'Preserves edited YAML settings and removes legacy non-secret project fields from persistent KDBX storage' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecretJson -Name ProjectSettings -Value @{
            SecretStorage = 'KeyVault'; ProjectName = 'old-project'
            GitHubRepositoryUrl = 'https://github.com/example/old.git'; LocalPath = 'C:\Old'
            PersonalAccessToken = 'synthetic-pat'
            BuildAgents = @{ UserName = 'old-worker'; AzureRoleSize = 'old-size'; Password = 'synthetic-password' }
        }
        $settings = @{
            SecretStorage = 'Kdbx'; ProjectName = 'new-project'
            GitHubRepositoryUrl = 'https://github.com/example/new.git'; LocalPath = 'C:\New'
            BuildAgents = @{ UserName = 'new-worker'; AzureRoleSize = 'new-size' }
        }
        $datum = @{ Global = @{ ProjectSettings = $settings } }
        Get-M365DscKdbxProjectSettings -Datum $datum | Out-Null
        $settings.ProjectName | Should -Be 'new-project'
        $settings.SecretStorage | Should -Be 'Kdbx'
        $settings.GitHubRepositoryUrl | Should -Be 'https://github.com/example/new.git'
        $settings.LocalPath | Should -Be 'C:\New'
        $settings.BuildAgents.UserName | Should -Be 'new-worker'
        $settings.BuildAgents.AzureRoleSize | Should -Be 'new-size'
        $settings.BuildAgents.Password | Should -Be 'synthetic-password'
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        $record = Get-M365DscSecret -Name ProjectSettings
        try {
            $saved = [Net.NetworkCredential]::new('', $record).Password | ConvertFrom-Json -AsHashtable
            @($saved.Keys) | Should -HaveCount 2
            @($saved.BuildAgents.Keys) | Should -HaveCount 1
            $saved.PersonalAccessToken | Should -Be 'synthetic-pat'
            $saved.BuildAgents.Password | Should -Be 'synthetic-password'
        } finally { $record.Dispose() }
    }
    It 'Loads only a requested credential without requiring or replacing worker configuration' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecretJson -Name ProjectSettings -Value @{ PersonalAccessToken = 'synthetic-pat' }
        $datum = @{ Global = @{ ProjectSettings = @{ ProjectName = '<ConfigureInYaml>' } } }
        $hydrated = Get-M365DscKdbxProjectSettings -Datum $datum -CredentialType personal-access-token
        $hydrated.Global.ProjectSettings.PersonalAccessToken | Should -Be 'synthetic-pat'
        $hydrated.Global.ProjectSettings.ProjectName | Should -Be '<ConfigureInYaml>'
        { Get-M365DscKdbxProjectSettings -Datum $datum -CredentialType build-agent-password } | Should -Throw '*missing the worker password*'
        $record = Get-M365DscSecret ProjectSettings
        try {
            $saved = [Net.NetworkCredential]::new('', $record).Password | ConvertFrom-Json -AsHashtable
            @($saved.Keys) | Should -HaveCount 1
        } finally { $record.Dispose() }
    }
    It 'Migrates legacy environment identifiers to YAML without reverting edited workload flags' {
        Import-Module powershell-yaml -ErrorAction Stop
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $metadata = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'synthetic-tenant'; AzSubscriptionId = 'synthetic-subscription'
            HasExchangeOnline = $true; HasSharePointOnline = $true
            Identities = @(@{ Name = 'Export'; ApplicationId = 'synthetic-app'; CertificateThumbprint = 'synthetic-thumb' })
        }
        Set-M365DscSecretJson -Name Environment/Dev -Value $metadata
        $azurePath = Join-Path $TestDrive 'Azure.yml'
        @{ Environments = @{ Dev = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; HasExchangeOnline = $false; HasSharePointOnline = $false
            CustomSetting = 'preserve-this'
        } } } | ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        Test-M365DscSecret Environment/Dev | Should -BeFalse
        $environment = (Get-Content -LiteralPath $azurePath -Raw | ConvertFrom-Yaml).Environments.Dev
        $environment.AzTenantId | Should -Be 'synthetic-tenant'
        $environment.AzSubscriptionId | Should -Be 'synthetic-subscription'
        $environment.Identities[0].ApplicationId | Should -Be 'synthetic-app'
        $environment.HasExchangeOnline | Should -BeFalse
        $environment.HasSharePointOnline | Should -BeFalse
        $environment.CustomSetting | Should -Be 'preserve-this'
        Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath
    }
    It 'Refuses conflicting migration without changing YAML or deleting the recovery record' {
        Import-Module powershell-yaml -ErrorAction Stop
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecretJson -Name Environment/Dev -Value @{
            AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'legacy-tenant'; AzSubscriptionId = 'legacy-subscription'
            Identities = @(@{ Name = 'Export'; ApplicationId = 'legacy-app'; CertificateThumbprint = 'legacy-thumb' })
        }
        $azurePath = Join-Path $TestDrive 'Azure.yml'
        @{ Environments = @{ Dev = @{ AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'configured-tenant' } } } |
            ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        $before = Get-Content -LiteralPath $azurePath -Raw
        { Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath } | Should -Throw '*conflicts*'
        (Get-Content -LiteralPath $azurePath -Raw) | Should -Be $before
        Test-M365DscSecret Environment/Dev | Should -BeTrue
    }
    It 'Retains legacy recovery records when migration persistence fails' {
        Import-Module powershell-yaml -ErrorAction Stop
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecretJson -Name Environment/Dev -Value @{
            AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'synthetic-tenant'; AzSubscriptionId = 'synthetic-subscription'
            Identities = @(@{ Name = 'Export'; ApplicationId = 'synthetic-app'; CertificateThumbprint = 'synthetic-thumb' })
        }
        $azurePath = Join-Path $TestDrive 'Azure.yml'
        @{ Environments = @{ Dev = @{ AzTenantName = 'synthetic.onmicrosoft.com' } } } |
            ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        Mock -ModuleName Store Save-KdbxStore { throw 'Synthetic migration persistence failure' }
        { Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath } | Should -Throw '*persistence failure*'
        Test-M365DscSecret Environment/Dev | Should -BeTrue
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        Test-M365DscSecret Environment/Dev | Should -BeTrue
    }
    It 'Hydrates the real Datum file provider without assigning its read-only project settings accessor' {
        $env:PSModulePath += [IO.Path]::PathSeparator + (Join-Path $PSScriptRoot '..\..\output\RequiredModules')
        Import-Module Datum -ErrorAction Stop
        Import-Module Datum.ProtectedData -ErrorAction Stop
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecretJson -Name ProjectSettings -Value @{
            SecretStorage = 'Kdbx'; OrganizationName = 'synthetic-org'; ProjectName = 'synthetic-project'
            RepositoryName = 'synthetic-repo'; LocalPath = 'C:\SyntheticTarget'; AgentPoolName = 'synthetic-pool'
            PersonalAccessToken = 'synthetic-pat'; BuildAgents = @{ Password = 'synthetic-worker-password' }
        }
        $datum = New-DatumStructure -DefinitionFile "$PSScriptRoot\..\..\source\Datum.yml"
        $projectName = $datum.Global.ProjectSettings.ProjectName
        $githubUrl = $datum.Global.ProjectSettings.GitHubRepositoryUrl
        $workerSize = $datum.Global.ProjectSettings.BuildAgents.AzureRoleSize
        $publicSettings = Get-Content -LiteralPath "$PSScriptRoot\..\..\source\Global\ProjectSettings.yml" -Raw
        $hydrated = Get-M365DscKdbxProjectSettings -Datum $datum
        $hydrated.Global.ProjectSettings.ProjectName | Should -Be $projectName
        $hydrated.Global.ProjectSettings.GitHubRepositoryUrl | Should -Be $githubUrl
        $hydrated.Global.ProjectSettings.BuildAgents.AzureRoleSize | Should -Be $workerSize
        $hydrated.Global.ProjectSettings.PersonalAccessToken | Should -Be 'synthetic-pat'
        $hydrated.Global.ProjectSettings.BuildAgents.Password | Should -Be 'synthetic-worker-password'
        $datum.Global.Azure.Environments.Dev.AzSubscriptionId = 'synthetic-subscription'
        $datum.Global.Azure.Environments.Dev.AzTenantId = 'synthetic-tenant'
        $datum.Global.Azure.Environments.Dev.Identities = @(@{ Name = 'Export'; ApplicationId = 'synthetic-application' })
        $hydrated = Update-M365DscDatumFromKdbx -Datum $datum -EnvironmentName Dev
        $hydrated.Global.Azure.Environments.Dev.AzSubscriptionId | Should -Be 'synthetic-subscription'
        $hydrated.Global.Azure.Environments.Dev.AzTenantId | Should -Be 'synthetic-tenant'
        (Get-Content -LiteralPath "$PSScriptRoot\..\..\source\Global\ProjectSettings.yml" -Raw) | Should -Be $publicSettings
    }
    It 'Rejects tampered encrypted data' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Close-M365DscSecretStore
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[$bytes.Length - 20] = $bytes[$bytes.Length - 20] -bxor 1
        [IO.File]::WriteAllBytes($path, $bytes)
        { Open-M365DscSecretStore -Path $path -Password $password } | Should -Throw '*Could not open*'
        Mock Read-Host -ModuleName Store { $password.Copy() }
        { Open-M365DscSecretStore -Path $path } | Should -Throw '*Could not open*'
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly
    }
    It 'Recovers the encrypted PFX attachment with its original private key' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $certificate = $null
        $pfxPassword = ConvertTo-SecureString 'synthetic-pfx-password' -AsPlainText -Force
        try {
            $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
                'CN=SyntheticKdbxTest', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
                [Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $certificate = $request.CreateSelfSigned([DateTimeOffset]::Now.AddMinutes(-1), [DateTimeOffset]::Now.AddDays(1))
            $pfx = $certificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $pfxPassword)
            Set-M365DscSecret -Name 'Certificate/Dev/M365DscLcmApplication' -Value $pfxPassword -Attachment $pfx
            Close-M365DscSecretStore
            Open-M365DscSecretStore -Path $path -Password $password
            $stored = Get-M365DscStoredCertificate -EnvironmentName Dev -IdentityName M365DscLcmApplication
            try {
                $stored.Thumbprint | Should -Be $certificate.Thumbprint
                $stored.Pfx | Should -Be $pfx
            } finally {
                $stored.Password.Dispose()
                [Array]::Clear($stored.Pfx, 0, $stored.Pfx.Length)
            }
        } finally {
            if ($certificate) { $certificate.Dispose() }
            $rsa.Dispose()
            $pfxPassword.Dispose()
        }
    }
}
