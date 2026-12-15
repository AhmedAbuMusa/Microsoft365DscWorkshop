BeforeAll {
    Import-Module $PSScriptRoot\..\..\lab\Secrets\Kdbx\Store.psm1 -Force
    $script:contextStub = New-Module -Name KdbxStoreTestContext -ScriptBlock {
        function Connect-M365DscEnvironmentContext { param($TenantName) }
        Export-ModuleMember -Function Connect-M365DscEnvironmentContext
    }
    Import-Module $script:contextStub -Global
    function New-TestKdbxCheckout {
        $root = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $root -ItemType Directory
        git -C $root init --quiet
        if ($LASTEXITCODE -ne 0) { throw 'Could not initialize the synthetic Git checkout.' }
        [IO.File]::WriteAllText((Join-Path $root '.gitignore'), "/.local/`n")
        & (Get-Module Store) { param($Root) $script:RepositoryRoot = $Root } $root
        return $root
    }
}
AfterAll {
    Remove-Module $script:contextStub
}
Describe 'Separate KDBX operator storage' {
    BeforeEach {
        $path = Join-Path $TestDrive "$([Guid]::NewGuid().ToString('N'))\operator.kdbx"
        $password = ConvertTo-SecureString 'synthetic-long-passphrase' -AsPlainText -Force
        $previousPath = $env:M365DSC_SECRET_STORE
        $previousRoot = & (Get-Module Store) { $script:RepositoryRoot }
    }
    AfterEach {
        Close-M365DscSecretStore
        Clear-M365DscKdbxProtectedPassword
        $password.Dispose()
        $env:M365DSC_SECRET_STORE = $previousPath
        & (Get-Module Store) { param($Root) $script:RepositoryRoot = $Root } $previousRoot
    }
    It 'Removes only the verified application binding and retains certificates across reopening' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $id = ConvertTo-SecureString '11111111-1111-1111-1111-111111111111' -AsPlainText -Force
        try {
            Set-M365DscSecret -Name 'Application/Dev/Setup' -Value $id
            Set-M365DscSecret -Name 'Certificate/Dev/Setup' -Value $password
            { Remove-M365DscApplicationBinding -EnvironmentName Dev -IdentityName Setup -ApplicationId 'other' } | Should -Throw '*changed*'
            Test-M365DscSecret 'Application/Dev/Setup' | Should -BeTrue
            Remove-M365DscApplicationBinding -EnvironmentName Dev -IdentityName Setup -ApplicationId '11111111-1111-1111-1111-111111111111'
        }
        finally { $id.Dispose() }
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        Test-M365DscSecret 'Application/Dev/Setup' | Should -BeFalse
        Test-M365DscSecret 'Certificate/Dev/Setup' | Should -BeTrue
    }
    It 'Retains an application binding when removal cannot be persisted' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecret -Name 'Application/Dev/Setup' -Value $password
        Mock -ModuleName Store Save-KdbxStore { throw 'Synthetic save failure' }
        { Remove-M365DscApplicationBinding -EnvironmentName Dev -IdentityName Setup -ApplicationId 'synthetic-long-passphrase' } |
            Should -Throw '*Synthetic save failure*'
        Test-M365DscSecret 'Application/Dev/Setup' | Should -BeTrue
    }
    It 'Retains expired certificate history for rotation and removes only staged records' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $rsa = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=SyntheticExpired', $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-400),[DateTimeOffset]::Now.AddDays(-1))
        $pfxPassword = ConvertTo-SecureString 'synthetic-only-pfx-password' -AsPlainText -Force
        $pfx = $certificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Pfx,$pfxPassword)
        try {
            Set-M365DscSecret -Name 'Certificate/Dev/Automation' -Value $pfxPassword -Attachment $pfx
            Set-M365DscSecret -Name 'PendingCertificate/Dev/Automation' -Value $pfxPassword -Attachment $pfx
            { Get-M365DscStoredCertificate -EnvironmentName Dev -IdentityName Automation } | Should -Throw '*expired*'
            $recovery = Get-M365DscStoredCertificate -EnvironmentName Dev -IdentityName Automation -AllowExpired
            try {
                $recovery.Thumbprint | Should -Be $certificate.Thumbprint
                ($recovery.NotAfter - $recovery.NotBefore).TotalDays | Should -Be 399
            }
            finally { $recovery.Password.Dispose(); [Array]::Clear($recovery.Pfx,0,$recovery.Pfx.Length) }
            Remove-M365DscPendingCertificate -EnvironmentName Dev -IdentityName Automation
            Test-M365DscSecret -Name 'PendingCertificate/Dev/Automation' | Should -BeFalse
            Test-M365DscSecret -Name 'Certificate/Dev/Automation' | Should -BeTrue
        }
        finally {
            $pfxPassword.Dispose()
            [Array]::Clear($pfx,0,$pfx.Length)
            $certificate.Dispose()
            $rsa.Dispose()
        }
    }

    It 'Opens a copied encrypted database with only the password, rejects a wrong password and coexists with Azure modules' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $value = ConvertTo-SecureString 'synthetic-secret-value' -AsPlainText -Force
        try { Set-M365DscSecret -Name 'test' -Value $value } finally { $value.Dispose() }
        $deployment = Get-M365DscDeploymentId
        $versions = Import-PowerShellDataFile $PSScriptRoot\..\..\RequiredModules.psd1
        $moduleRoot = Join-Path $PSScriptRoot '..\..\output\RequiredModules'
        foreach ($name in 'Az.Accounts','Az.Resources') {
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
    It 'Retains a DPAPI-protected passphrase for another process in the same bootstrap session' {
        Open-M365DscSecretStore -Path $path -Password $password -Create -RetainPasswordForSession
        $protectedPassword = Get-M365DscKdbxProtectedPassword
        $protectedPassword | Should -Not -Be 'synthetic-long-passphrase'
        Close-M365DscSecretStore

        $childPassword = ConvertTo-SecureString -String $protectedPassword
        try
        {
            Open-M365DscSecretStore -Path $path -Password $childPassword
            Get-M365DscDeploymentId | Should -Not -BeNullOrEmpty
        }
        finally { $childPassword.Dispose() }
    }
    It 'Rejects non-ignored Git checkout directories even when the database extension is ignored' {
        { Open-M365DscSecretStore -Path "$PSScriptRoot\operator.kdbx" -Password $password -Create } |
            Should -Throw '*entire KDBX directory must be ignored*'
        Test-Path -LiteralPath "$PSScriptRoot\operator.kdbx" | Should -BeFalse
    }
    It 'Creates and reopens the repo-relative default independently of the current directory and ignores all recovery files' {
        $root = New-TestKdbxCheckout
        $env:M365DSC_SECRET_STORE = $null
        Push-Location -LiteralPath $TestDrive
        try {
            Open-M365DscSecretStore -Password $password -Create
            $expectedPath = Join-Path $root '.local\Secrets\operator.kdbx'
            $env:M365DSC_SECRET_STORE | Should -Be $expectedPath
            $deployment = Get-M365DscDeploymentId
            Set-M365DscSecret -Name test -Value $password
            $ignored = @(git -C $root check-ignore -- '.local/Secrets/operator.kdbx' '.local/Secrets/operator.kdbx.bak' `
                    '.local/Secrets/operator.kdbx.lock' '.local/Secrets/operator.kdbx.synthetic.tmp')
            $LASTEXITCODE | Should -Be 0
            $ignored | Should -HaveCount 4
            @(git -C $root ls-files --others --exclude-standard) | Should -Not -Match 'operator\.kdbx'
            Close-M365DscSecretStore
            Open-M365DscSecretStore -Path '.local\Secrets\operator.kdbx' -Password $password
            Get-M365DscDeploymentId | Should -Be $deployment
        } finally { Pop-Location }
    }
    It 'Reopens the YAML-selected database across sessions while honoring explicit and environment overrides' {
        $root = New-TestKdbxCheckout
        $settingsDirectory = Join-Path $root 'source\Global'
        $null = New-Item $settingsDirectory -ItemType Directory -Force
        Set-Content (Join-Path $settingsDirectory 'ProjectSettings.yml') "SecretStorePath: '.local\Secrets-selected\operator.kdbx'"
        $selectedPath = Join-Path $root '.local\Secrets-selected\operator.kdbx'
        Open-M365DscSecretStore -Path $selectedPath -Password $password -Create
        Set-M365DscSecretJson -Name ProjectSettings -Value @{ PersonalAccessToken = 'synthetic-saved-pat' }
        $deployment = Get-M365DscDeploymentId
        Close-M365DscSecretStore
        $env:M365DSC_SECRET_STORE = $null
        Push-Location $TestDrive
        try {
            Open-M365DscSecretStore -Password $password
            Get-M365DscDeploymentId | Should -Be $deployment
            (Get-M365DscKdbxProjectCredentials).PersonalAccessToken | Should -Be 'synthetic-saved-pat'
            $env:M365DSC_SECRET_STORE = '.local\Secrets-override\operator.kdbx'
            Resolve-M365DscKdbxPath | Should -Be (Join-Path $root '.local\Secrets-override\operator.kdbx')
            Resolve-M365DscKdbxPath -Path '.local\Secrets-explicit\operator.kdbx' |
                Should -Be (Join-Path $root '.local\Secrets-explicit\operator.kdbx')
        } finally { Pop-Location }
    }
    It 'Refuses a force-tracked database even inside an ignored private directory' {
        $root = New-TestKdbxCheckout
        $directory = Join-Path $root '.local\Secrets[1]'
        $null = New-Item -Path $directory -ItemType Directory
        $trackedPath = Join-Path $directory 'operator.kdbx'
        [IO.File]::WriteAllText($trackedPath, 'synthetic-tracked-file')
        git -C $root --literal-pathspecs add --force -- '.local/Secrets[1]/operator.kdbx'
        $LASTEXITCODE | Should -Be 0
        { Open-M365DscSecretStore -Path '.local\Secrets[1]\operator.kdbx' -Password $password } |
            Should -Throw '*contains tracked files*'
        [IO.File]::ReadAllText($trackedPath) | Should -Be 'synthetic-tracked-file'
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
        Mock Read-Host -ModuleName Store { '' }
        Mock Read-Host -ModuleName Store { $answers.Dequeue() } -ParameterFilter { $AsSecureString }
        Mock Write-Warning -ModuleName Store {}
        Open-M365DscSecretStore -Path $path
        Get-M365DscDeploymentId | Should -Be $deploymentId
        (Get-FileHash -LiteralPath $path).Hash | Should -Be $hash
        Should -Invoke Read-Host -ModuleName Store -Times 3 -Exactly -ParameterFilter { $AsSecureString }
        Should -Invoke Read-Host -ModuleName Store -Times 2 -Exactly -ParameterFilter { $Prompt -like 'KDBX database:*' }
        Should -Invoke Write-Warning -ModuleName Store -Times 2 -Exactly
    }
    It 'Does not prompt again for a locked database or an explicit incorrect password' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Close-M365DscSecretStore
        Mock Read-Host -ModuleName Store { '' }
        Mock Read-Host -ModuleName Store { $password.Copy() } -ParameterFilter { $AsSecureString }
        Mock Read-Host -ModuleName Store { '2' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        $lock = [IO.File]::Open("$path.lock", [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { { Open-M365DscSecretStore -Path $path } | Should -Throw '*cancelled*' }
        finally { $lock.Dispose() }
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly -ParameterFilter { $AsSecureString }
        $wrong = ConvertTo-SecureString 'synthetic-incorrect' -AsPlainText -Force
        try { { Open-M365DscSecretStore -Path $path -Password $wrong } | Should -Throw '*Could not open*' }
        finally { $wrong.Dispose() }
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly -ParameterFilter { $AsSecureString }
    }
    It 'Offers creation again after a wrong passphrase and creates a separate database without changing the original' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $oldDeployment = Get-M365DscDeploymentId
        Close-M365DscSecretStore
        $oldHash = (Get-FileHash -LiteralPath $path).Hash
        $newPath = Join-Path $TestDrive 'fresh\operator.kdbx'
        $choices = [Collections.Generic.Queue[string]]::new()
        $choices.Enqueue('1')
        $choices.Enqueue('2')
        $secrets = [Collections.Generic.Queue[securestring]]::new()
        foreach ($value in 'incorrect-synthetic-passphrase','synthetic-new-passphrase','synthetic-new-passphrase') {
            $secrets.Enqueue((ConvertTo-SecureString $value -AsPlainText -Force))
        }
        Mock Read-Host -ModuleName Store { $choices.Dequeue() } -ParameterFilter { $Prompt -like 'KDBX database:*' }
        Mock Read-Host -ModuleName Store { $newPath } -ParameterFilter { $Prompt -like 'New KDBX database path*' }
        Mock Read-Host -ModuleName Store { $secrets.Dequeue() } -ParameterFilter { $AsSecureString }
        Mock Read-Host -ModuleName Store { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        Mock Write-Warning -ModuleName Store {}
        Open-M365DscSecretStore -Path $path
        Get-M365DscDeploymentId | Should -Not -Be $oldDeployment
        $env:M365DSC_SECRET_STORE | Should -Be $newPath
        Test-M365DscSecret ProjectSettings | Should -BeFalse
        (Get-FileHash -LiteralPath $path).Hash | Should -Be $oldHash
        Should -Invoke Read-Host -ModuleName Store -Times 2 -Exactly -ParameterFilter {
            $Prompt -like 'KDBX database:*' -and $Prompt -match '\[2\] Create a new database from scratch'
        }
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Confirm KDBX passphrase' }
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        Get-M365DscDeploymentId | Should -Be $oldDeployment
    }
    It 'Rejects invalid choices and occupied creation paths without overwriting or asking for a passphrase first' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $deployment = Get-M365DscDeploymentId
        Close-M365DscSecretStore
        $hash = (Get-FileHash -LiteralPath $path).Hash
        $choices = [Collections.Generic.Queue[string]]::new()
        foreach ($choice in 'invalid','2','1') { $choices.Enqueue($choice) }
        Mock Read-Host -ModuleName Store { $choices.Dequeue() } -ParameterFilter { $Prompt -like 'KDBX database:*' }
        Mock Read-Host -ModuleName Store { $path } -ParameterFilter { $Prompt -like 'New KDBX database path*' }
        Mock Read-Host -ModuleName Store { $password.Copy() } -ParameterFilter { $AsSecureString }
        $retryAnswers = [Collections.Generic.Queue[string]]::new()
        $retryAnswers.Enqueue('1')
        $retryAnswers.Enqueue('2')
        Mock Read-Host -ModuleName Store { $retryAnswers.Dequeue() } -ParameterFilter { $Prompt -like 'Input retry:*' }
        Mock Write-Warning -ModuleName Store {}
        { Open-M365DscSecretStore -Path $path } | Should -Throw '*cancelled*'
        Open-M365DscSecretStore -Path $path -Password $password
        Get-M365DscDeploymentId | Should -Be $deployment
        (Get-FileHash -LiteralPath $path).Hash | Should -Be $hash
        Should -Invoke Read-Host -ModuleName Store -Times 0 -Exactly -ParameterFilter { $AsSecureString }
        Should -Invoke Write-Warning -ModuleName Store -Times 1 -Exactly -ParameterFilter { $Message -like '*already exists*' }
        Should -Invoke Write-Warning -ModuleName Store -Times 1 -Exactly -ParameterFilter { $Message -like '*No database was selected*' }
    }
    It 'Creates a new database in a unique ignored repo-relative directory when its path prompt is left empty' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Close-M365DscSecretStore
        $root = New-TestKdbxCheckout
        Mock Read-Host -ModuleName Store { '2' } -ParameterFilter { $Prompt -like 'KDBX database:*' }
        Mock Read-Host -ModuleName Store { '' } -ParameterFilter { $Prompt -like 'New KDBX database path*' }
        Mock Read-Host -ModuleName Store { $password.Copy() } -ParameterFilter { $AsSecureString }
        Mock Write-Warning -ModuleName Store {}
        Open-M365DscSecretStore -Path $path
        $env:M365DSC_SECRET_STORE | Should -BeLike "$root\.local\Secrets-*\operator.kdbx"
        Test-Path -LiteralPath $env:M365DSC_SECRET_STORE | Should -BeTrue
        Test-Path -LiteralPath $path | Should -BeTrue
    }
    It 'Requires matching new passphrases before creating a database' {
        $answers = [Collections.Generic.Queue[securestring]]::new()
        $answers.Enqueue($password.Copy())
        $answers.Enqueue((ConvertTo-SecureString 'synthetic-other-passphrase' -AsPlainText -Force))
        Mock Read-Host -ModuleName Store { $answers.Dequeue() } -ParameterFilter { $AsSecureString }
        Mock Read-Host -ModuleName Store { '2' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        { Open-M365DscSecretStore -Path $path -Create } | Should -Throw '*cancelled*'
        Test-Path -LiteralPath $path | Should -BeFalse
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Confirm KDBX passphrase' }
    }
    It 'Never overwrites a file that appears after the initial new-database path check' {
        $null = New-Item -Path (Split-Path $path -Parent) -ItemType Directory
        Mock Read-Host -ModuleName Store { $password.Copy() } -ParameterFilter { $AsSecureString }
        Mock Read-Host -ModuleName Store {
            [IO.File]::WriteAllText($path, 'synthetic-concurrent-file')
            $password.Copy()
        } -ParameterFilter { $Prompt -eq 'Confirm KDBX passphrase' }
        Mock Read-Host -ModuleName Store { '2' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        { Open-M365DscSecretStore -Path $path -Create } | Should -Throw '*cancelled*'
        [IO.File]::ReadAllText($path) | Should -Be 'synthetic-concurrent-file'
    }
    It 'Retries a short new passphrase and mismatched confirmation without creating the database early' {
        $answers = [Collections.Generic.Queue[string]]::new()
        foreach ($value in 'short','1234567890123456','mismatched-confirmation','1234567890123456') { $answers.Enqueue($value) }
        Mock Read-Host -ModuleName Store {
            Test-Path -LiteralPath $path | Should -BeFalse
            ConvertTo-SecureString ($answers.Dequeue()) -AsPlainText -Force
        } -ParameterFilter { $AsSecureString }
        Mock Read-Host -ModuleName Store { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        Open-M365DscSecretStore -Path $path -Create
        Test-Path -LiteralPath $path | Should -BeTrue
        Should -Invoke Read-Host -ModuleName Store -Times 2 -Exactly -ParameterFilter { $Prompt -eq 'Confirm KDBX passphrase' }
        Should -Invoke Read-Host -ModuleName Store -Times 2 -Exactly -ParameterFilter { $Prompt -like 'Input retry:*' }
    }
    It 'Hydrates encrypted identifiers without replacing YAML tenant names or workload flags' {
        Import-Module $PSScriptRoot\..\..\lab\Secrets\SecretBackend.psm1 -Force
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Set-M365DscSecretJson -Name ProjectSettings -Value @{
            SecretStorage = 'Kdbx'; OrganizationName = 'synthetic-org'; ProjectName = 'synthetic-project'
            RepositoryName = 'synthetic-repo'; LocalPath = 'C:\SyntheticTarget'; AgentPoolName = 'synthetic-pool'
            PersonalAccessToken = 'synthetic-pat'; BuildAgents = @{ Password = 'synthetic-password' }
        }
        Set-M365DscSecretJson -Name Environment/Dev -Value @{
            AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'synthetic-tenant'
            AzSubscriptionId = 'synthetic-subscription'; HasExchangeOnline = $true
            Identities = @(@{ Name = 'M365DscSetupApplication'; ApplicationId = 'synthetic-app'; CertificateThumbprint = 'synthetic-thumbprint' })
        }
        $datum = @{ Global = @{
            ProjectSettings = @{ SecretStorage = 'Kdbx'; BuildAgents = @{ UserName = 'yaml-worker' } }
            Azure = @{ Environments = @{ Dev = @{
                AzTenantName = 'synthetic.onmicrosoft.com'; HasExchangeOnline = $false
                Identities = @(@{ Name = 'M365DscSetupApplication' })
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
            $hydrated.Global.Azure.Environments.Dev.AzTenantName = 'another.onmicrosoft.com'
            { Update-M365DscEnvironmentMetadata -Datum $datum -ProjectName synthetic -EnvironmentName Dev } |
                Should -Throw '*does not match environment*'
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
    It 'Retains encrypted environment identifiers across reopening and repeated writes while keeping YAML name-only' {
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
            Identities = @(@{ Name = 'Export' })
        } } } | ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        Test-M365DscSecret Environment/Dev | Should -BeTrue
        $environment = (Get-Content -LiteralPath $azurePath -Raw | ConvertFrom-Yaml).Environments.Dev
        @($environment.Keys | Sort-Object) | Should -Be @('AzTenantName','HasExchangeOnline','HasSharePointOnline','Identities')
        @($environment.Identities[0].Keys) | Should -Be @('Name')
        $environment.HasExchangeOnline | Should -BeFalse
        $environment.HasSharePointOnline | Should -BeFalse
        $stored = Get-M365DscSecret Environment/Dev
        try {
            $saved = [Net.NetworkCredential]::new('', $stored).Password | ConvertFrom-Json -AsHashtable
            $saved.AzTenantId | Should -Be 'synthetic-tenant'
            $saved.Identities[0].ApplicationId | Should -Be 'synthetic-app'
            $saved.ContainsKey('HasExchangeOnline') | Should -BeFalse
        } finally { $stored.Dispose() }
        $before = Get-Content -LiteralPath $azurePath -Raw
        Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath
        Save-M365DscKdbxEnvironmentConfiguration -Path $azurePath -EnvironmentName Dev -Metadata $metadata
        (Get-Content -LiteralPath $azurePath -Raw) | Should -Be $before
    }
    It 'Migrates old YAML identifiers into encrypted storage before removing them from the public file' {
        Import-Module powershell-yaml -ErrorAction Stop
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $azurePath = Join-Path $TestDrive 'Azure.yml'
        @{ Environments = @{ Dev = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; AzTenantId = 'synthetic-tenant'; AzSubscriptionId = 'synthetic-subscription'
            HasExchangeOnline = $false; HasSharePointOnline = $false
            Identities = @(@{ Name = 'Export'; ApplicationId = 'synthetic-app'; CertificateThumbprint = 'synthetic-thumb' })
        } } } | ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath
        $environment = (Get-Content -LiteralPath $azurePath -Raw | ConvertFrom-Yaml).Environments.Dev
        @($environment.Keys) | Should -HaveCount 4
        @($environment.Identities[0].Keys) | Should -Be @('Name')
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        $datum = @{ Global = @{ Azure = @{ Environments = @{ Dev = $environment } } } }
        $hydrated = Update-M365DscDatumFromKdbx -Datum $datum -EnvironmentName Dev
        $hydrated.Global.Azure.Environments.Dev.AzTenantId | Should -Be 'synthetic-tenant'
        $hydrated.Global.Azure.Environments.Dev.Identities[0].CertificateThumbprint | Should -Be 'synthetic-thumb'
    }
    It 'Recovers an older database using saved application and certificate bindings without recreating them' {
        Import-Module powershell-yaml -ErrorAction Stop
        $root = New-TestKdbxCheckout
        $directory = Join-Path $root 'source\Global'
        New-Item -Path $directory -ItemType Directory -Force | Out-Null
        $azurePath = Join-Path $directory 'Azure.yml'
        $environment = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; HasExchangeOnline = $false; HasSharePointOnline = $false
            Identities = @(@{ Name = 'Export' })
        }
        @{ Environments = @{ Dev = $environment } } | ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $applicationId = ConvertTo-SecureString 'synthetic-app' -AsPlainText -Force
        try { Set-M365DscSecret -Name Application/Dev/Export -Value $applicationId } finally { $applicationId.Dispose() }
        Mock Connect-M365DscEnvironmentContext -ModuleName Store {
            @{ Tenant = @{ Id = 'synthetic-tenant' }; Subscription = @{ Id = 'synthetic-subscription' } }
        } -ParameterFilter { $TenantName -eq 'synthetic.onmicrosoft.com' }
        Mock Get-M365DscStoredCertificate -ModuleName Store {
            @{ Thumbprint = 'synthetic-thumb'; Pfx = [byte[]]@(1,2,3); Password = ConvertTo-SecureString 'synthetic-pfx-password' -AsPlainText -Force }
        }
        $datum = @{ Global = @{ Azure = @{ Environments = @{ Dev = $environment } } } }
        $hydrated = Update-M365DscDatumFromKdbx -Datum $datum -EnvironmentName Dev
        $hydrated.Global.Azure.Environments.Dev.Identities[0].ApplicationId | Should -Be 'synthetic-app'
        $publicEnvironment = (Get-Content -LiteralPath $azurePath -Raw | ConvertFrom-Yaml).Environments.Dev
        @($publicEnvironment.Keys) | Should -HaveCount 4
        @($publicEnvironment.Identities[0].Keys) | Should -Be @('Name')
        Close-M365DscSecretStore
        Open-M365DscSecretStore -Path $path -Password $password
        $datum.Global.Azure.Environments.Dev = $publicEnvironment
        Update-M365DscDatumFromKdbx -Datum $datum -EnvironmentName Dev | Out-Null
        Should -Invoke Connect-M365DscEnvironmentContext -ModuleName Store -Times 1 -Exactly
        Should -Invoke Get-M365DscStoredCertificate -ModuleName Store -Times 1 -Exactly
    }
    It 'Retains recovered identifiers in the real Datum provider after saving multiple environments and reuses loaded YAML commands' {
        $env:PSModulePath += [IO.Path]::PathSeparator + (Join-Path $PSScriptRoot '..\..\output\RequiredModules')
        Import-Module Datum -ErrorAction Stop
        $root = New-TestKdbxCheckout
        $source = Join-Path $root 'source'
        $directory = Join-Path $source 'Global'
        New-Item -Path $directory -ItemType Directory -Force | Out-Null
        $azurePath = Join-Path $directory 'Azure.yml'
        $environments = @{}
        foreach ($name in 'Dev','Test')
        {
            $environments[$name] = @{
                AzTenantName = "$($name.ToLowerInvariant()).example.com"
                HasExchangeOnline = $false; HasSharePointOnline = $false
                Identities = @(@{ Name = 'M365DscLcmApplication' }, @{ Name = 'M365DscExportApplication' })
            }
        }
        @{ Environments = $environments } | ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        $definitionPath = Join-Path $source 'Datum.yml'
        @{
            DatumStructure = @(@{ StoreName = 'Global'; StoreProvider = 'Datum::File'; StoreOptions = @{ Path = 'Global' } })
            ResolutionPrecedence = @('Global')
        } | ConvertTo-Yaml | Set-Content -LiteralPath $definitionPath
        $datum = New-DatumStructure -DefinitionFile $definitionPath
        Open-M365DscSecretStore -Path $path -Password $password -Create
        $applicationId = ConvertTo-SecureString '22222222-2222-3333-4444-555555555555' -AsPlainText -Force
        try {
            foreach ($name in 'Dev','Test')
            {
                foreach ($role in 'M365DscLcmApplication','M365DscExportApplication')
                {
                    Set-M365DscSecret -Name "Application/$name/$role" -Value $applicationId
                }
            }
        } finally { $applicationId.Dispose() }
        Mock Connect-M365DscEnvironmentContext -ModuleName Store {
            @{ Tenant = @{ Id = '01234567-89ab-cdef-0123-456789abcdef' }; Subscription = @{ Id = '11111111-2222-3333-4444-555555555555' } }
        }
        Mock Get-M365DscStoredCertificate -ModuleName Store {
            @{ Thumbprint = 'A' * 40; Pfx = [byte[]]@(1,2,3); Password = ConvertTo-SecureString 'synthetic-pfx-password' -AsPlainText -Force }
        }
        $hydrated = Update-M365DscDatumFromKdbx -Datum $datum -EnvironmentName Dev,Test
        Import-Module "$PSScriptRoot\..\..\pipelines\scripts\PipelineCredentials.psm1" -Force -ErrorAction Stop
        foreach ($name in 'Dev','Test')
        {
            $environment = Get-M365DscPipelineEnvironment -Datum $hydrated -EnvironmentName $name
            $environment.AzTenantId | Should -Be '01234567-89ab-cdef-0123-456789abcdef'
            $environment.Identities[0].ApplicationId | Should -Be '22222222-2222-3333-4444-555555555555'
        }
        Mock Import-Module -ModuleName Store { throw 'YAML aliases are already loaded; do not reimport the module.' } -ParameterFilter { $Name -eq 'powershell-yaml' }
        Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath
        $public = Get-Content -LiteralPath $azurePath -Raw | ConvertFrom-Yaml
        foreach ($environment in $public.Environments.Values)
        {
            @($environment.Keys) | Should -HaveCount 4
            @($environment.Identities[0].Keys) | Should -Be @('Name')
        }
        Should -Invoke Import-Module -ModuleName Store -Times 0 -ParameterFilter { $Name -eq 'powershell-yaml' }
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
        @{ Environments = @{ Dev = @{
            AzTenantName = 'synthetic.onmicrosoft.com'; HasSharePointOnline = $false; HasExchangeOnline = $false
        } } } |
            ConvertTo-Yaml | Set-Content -LiteralPath $azurePath
        $before = Get-Content -LiteralPath $azurePath -Raw
        Mock -ModuleName Store Save-KdbxStore { throw 'Synthetic migration persistence failure' }
        { Move-M365DscKdbxEnvironmentConfiguration -Path $azurePath } | Should -Throw '*persistence failure*'
        Test-M365DscSecret Environment/Dev | Should -BeTrue
        (Get-Content -LiteralPath $azurePath -Raw) | Should -Be $before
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
        $publicAzure = Get-Content -LiteralPath "$PSScriptRoot\..\..\source\Global\Azure.yml" -Raw
        Set-M365DscSecretJson -Name Environment/Dev -Value @{
            AzTenantName = $datum.Global.Azure.Environments.Dev.AzTenantName
            AzTenantId = 'synthetic-tenant'; AzSubscriptionId = 'synthetic-subscription'
            Identities = @($datum.Global.Azure.Environments.Dev.Identities | ForEach-Object {
                @{ Name = $_.Name; ApplicationId = 'synthetic-application'; CertificateThumbprint = 'synthetic-thumb' }
            })
        }
        $hydrated = Update-M365DscDatumFromKdbx -Datum $datum -EnvironmentName Dev
        $hydrated.Global.Azure.Environments.Dev.AzSubscriptionId | Should -Be 'synthetic-subscription'
        $hydrated.Global.Azure.Environments.Dev.AzTenantId | Should -Be 'synthetic-tenant'
        (Get-Content -LiteralPath "$PSScriptRoot\..\..\source\Global\ProjectSettings.yml" -Raw) | Should -Be $publicSettings
        (Get-Content -LiteralPath "$PSScriptRoot\..\..\source\Global\Azure.yml" -Raw) | Should -Be $publicAzure
    }
    It 'Rejects tampered encrypted data' {
        Open-M365DscSecretStore -Path $path -Password $password -Create
        Close-M365DscSecretStore
        $bytes = [IO.File]::ReadAllBytes($path)
        $bytes[$bytes.Length - 20] = $bytes[$bytes.Length - 20] -bxor 1
        [IO.File]::WriteAllBytes($path, $bytes)
        { Open-M365DscSecretStore -Path $path -Password $password } | Should -Throw '*Could not open*'
        Mock Read-Host -ModuleName Store { '' }
        Mock Read-Host -ModuleName Store { $password.Copy() } -ParameterFilter { $AsSecureString }
        Mock Read-Host -ModuleName Store { '2' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        { Open-M365DscSecretStore -Path $path } | Should -Throw '*cancelled*'
        Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly -ParameterFilter { $AsSecureString }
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
