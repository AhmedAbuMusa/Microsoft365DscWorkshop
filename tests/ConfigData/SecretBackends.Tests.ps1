BeforeAll {
    $env:PSModulePath += [IO.Path]::PathSeparator + (Join-Path $PSScriptRoot '..\..\output\RequiredModules')
    Import-Module $PSScriptRoot\..\..\lab\Secrets\SecretBackend.psm1 -Force
    Import-Module $PSScriptRoot\..\..\lab\Secrets\Kdbx\Store.psm1 -Force
}

Describe 'KDBX-only operator secret routing' {
    BeforeEach {
        $oldBackend = $env:M365DSC_SECRET_BACKEND
        $env:M365DSC_SECRET_BACKEND = $null
        $datum = @{ Global = @{ ProjectSettings = @{} } }
    }
    AfterEach {
        $env:M365DSC_SECRET_BACKEND = $oldBackend
    }

    It 'Defaults to KDBX without prompting for a backend' {
        Mock -ModuleName SecretBackend Read-Host { throw 'Unexpected backend prompt' }
        Get-M365DscSecretBackend -Datum $datum | Should -Be 'Kdbx'
        Select-M365DscSecretBackend -Datum $datum | Should -Be 'Kdbx'
        Should -Invoke -ModuleName SecretBackend Read-Host -Times 0
    }

    It 'Rejects an unsupported configured backend before opening storage' {
        $datum.Global.ProjectSettings.SecretStorage = 'KeyVault'
        Mock -ModuleName SecretBackend Import-KdbxBackend { throw 'Unexpected storage access' }
        { Get-M365DscProjectSecrets -Datum $datum } | Should -Throw '*Only Kdbx is supported*'
        Should -Invoke -ModuleName SecretBackend Import-KdbxBackend -Times 0
    }

    It 'Rejects an unsupported process override before metadata hydration' {
        $datum.Global.ProjectSettings.SecretStorage = 'Kdbx'
        $env:M365DSC_SECRET_BACKEND = 'KeyVault'
        Mock -ModuleName SecretBackend Import-KdbxBackend { throw 'Unexpected storage access' }
        { Update-M365DscEnvironmentMetadata -Datum $datum -ProjectName synthetic } |
            Should -Throw '*Only Kdbx is supported*'
        Should -Invoke -ModuleName SecretBackend Import-KdbxBackend -Times 0
    }

    It 'Routes requested credentials to KDBX and preserves public settings' {
        $datum.Global.ProjectSettings.ProjectName = 'synthetic-project'
        Mock -ModuleName SecretBackend Import-KdbxBackend {}
        Mock -ModuleName SecretBackend Get-M365DscKdbxProjectSettings {
            $Datum.Global.ProjectSettings.PersonalAccessToken = 'synthetic-pat'
            return $Datum
        }
        $hydrated = Get-M365DscProjectSecrets -Datum $datum -CredentialType personal-access-token
        $hydrated.Global.ProjectSettings.PersonalAccessToken | Should -Be 'synthetic-pat'
        $hydrated.Global.ProjectSettings.ProjectName | Should -Be 'synthetic-project'
        Should -Invoke -ModuleName SecretBackend Get-M365DscKdbxProjectSettings -Times 1 -Exactly -ParameterFilter {
            $CredentialType.Count -eq 1 -and $CredentialType[0] -eq 'personal-access-token'
        }
    }

    It 'Routes scoped metadata and credentials to KDBX' {
        Mock -ModuleName SecretBackend Import-KdbxBackend {}
        Mock -ModuleName SecretBackend Update-M365DscDatumFromKdbx { return $Datum }
        Update-M365DscEnvironmentMetadata -Datum $datum -ProjectName synthetic -EnvironmentName Dev `
            -IncludeCredentials -CredentialIdentityName Lcm | Should -Be $datum
        Should -Invoke -ModuleName SecretBackend Update-M365DscDatumFromKdbx -Times 1 -Exactly -ParameterFilter {
            $EnvironmentName -eq 'Dev' -and $IncludeCredentials -and $CredentialIdentityName -eq 'Lcm'
        }
    }

    It 'Loads public configuration without opening KDBX' {
        Mock -ModuleName SecretBackend Import-KdbxBackend { throw 'Configuration must not open KDBX' }
        Get-M365DscProjectConfiguration -Datum $datum | Should -Be $datum
        Should -Invoke -ModuleName SecretBackend Import-KdbxBackend -Times 0
    }

    It 'Updates the backend selector without changing unrelated YAML bytes' {
        $path = Join-Path $TestDrive 'ProjectSettings.yml'
        $original = "SecretStorage: KeyVault`r`nProjectName: '<ProjectName>' # keep`r`nOther: true`r`n"
        [IO.File]::WriteAllText($path, $original)
        Set-M365DscSecretBackendSetting -Path $path -Backend Kdbx
        [IO.File]::ReadAllText($path) | Should -Be ($original.Replace('SecretStorage: KeyVault', 'SecretStorage: Kdbx'))
        { Set-M365DscSecretBackendSetting -Path $path -Backend KeyVault } | Should -Throw
    }

    It 'Does not treat a managed identity as a KDBX master password' {
        { Update-M365DscEnvironmentMetadata -Datum $datum -ProjectName synthetic -ManagedIdentity } |
            Should -Throw '*cannot be unlocked using a managed identity*'
    }
}

Describe 'KDBX-bound bootstrap checkpoints' {
    It 'Produces different fingerprints for different KDBX deployments' {
        . "$PSScriptRoot\..\..\lab\BootstrapCheckpointStore.ps1"
        $identity = @{
            SecretBackend = 'Kdbx'
            SecretStoreIdentity = 'first-synthetic-deployment'
            OrganizationName = 'synthetic-org'
            ProjectName = 'synthetic-project'
            RepositoryName = 'synthetic-repository'
        }

        $first = Get-M365DscBootstrapDeploymentId -Identity $identity
        $identity.SecretStoreIdentity = 'second-synthetic-deployment'
        Get-M365DscBootstrapDeploymentId -Identity $identity | Should -Not -Be $first
    }
}

Describe 'Automated secret storage boundaries' {
    It 'Contains no automated Key Vault API calls or vault endpoints' {
        $root = (Resolve-Path "$PSScriptRoot\..\..").Path
        $forbidden = '\b[\w]+-AzKeyVault[\w]*\b|\b[\w]+-M365Dsc[\w]*KeyVault[\w]*\b|vault\.azure\.net|vaultcore\.azure\.net|Microsoft\.KeyVault/vaults'
        $violations = foreach ($directory in 'lab', 'pipelines', '.build')
        {
            foreach ($file in Get-ChildItem -LiteralPath (Join-Path $root $directory) -Recurse -File |
                Where-Object Extension -In '.ps1', '.psm1', '.psd1', '.yml', '.yaml', '.json', '.bicep')
            {
                if ((Get-Content -LiteralPath $file.FullName -Raw) -match $forbidden)
                {
                    $file.FullName
                }
            }
        }
        $violations | Should -BeNullOrEmpty
    }
}
