BeforeAll {
    Import-Module "$PSScriptRoot\..\..\lab\Secrets\Kdbx\Store.psm1" -Force
    $script:viewer = "$PSScriptRoot\..\..\lab\Secrets\Kdbx\Show Operator Secrets.ps1"
}

Describe 'Explicit local KDBX disclosure' {
    BeforeEach {
        $script:previousStore = $global:M365DscKdbxStore
        $global:M365DscKdbxStore = $null
        $script:previousModulePath = $env:PSModulePath
        $script:previousStorePath = $env:M365DSC_SECRET_STORE
        $script:events = [Collections.Generic.List[string]]::new()
        $script:displayed = [Collections.Generic.List[string]]::new()
        $script:confirmation = 'REVEAL'
        $script:selection = 'ProjectSettings'
        $script:records = @{
            ProjectSettings = '{"PersonalAccessToken":"synthetic-pat","BuildAgents":{"Password":"synthetic-worker-password"}}'
            'Certificate/Dev/Automation' = 'synthetic-certificate-password'
            'Environment/Dev' = '{"Identities":[{"Name":"Automation","ApplicationSecret":"synthetic-app-secret"}]}'
        }
        Mock Import-Module {}
        Mock Open-M365DscSecretStore { $script:events.Add('unlock') }
        Mock Close-M365DscSecretStore { $script:events.Add('close') }
        Mock Get-M365DscSecretName { $script:records.Keys | Sort-Object }
        Mock Get-M365DscSecret {
            param($Name)
            $script:events.Add("read:$Name")
            ConvertTo-SecureString $script:records[$Name] -AsPlainText -Force
        }
        Mock Read-Host {
            param($Prompt)
            if ($Prompt -like 'Reveal plaintext*') { return $script:confirmation }
            if ($Prompt -like 'Input retry:*') { return '1' }
            return $script:selection
        }
        Mock Write-Warning {}
        Mock Write-Host {
            param($Object)
            $script:displayed.Add([string]$Object)
        }
    }
    AfterEach {
        $global:M365DscKdbxStore = $script:previousStore
        $env:PSModulePath | Should -BeExactly $script:previousModulePath
        $env:M365DSC_SECRET_STORE | Should -BeExactly $script:previousStorePath
    }

    It 'Unlocks before showing selected PAT and worker password without reading other records' {
        $output = . $script:viewer -Name ProjectSettings
        $output | Should -BeNullOrEmpty
        $script:events[0] | Should -Be unlock
        $script:events[-1] | Should -Be close
        $script:displayed | Should -Contain $script:records.ProjectSettings
        Should -Invoke Open-M365DscSecretStore -Times 1 -Exactly -ParameterFilter { $ExistingOnly }
        Should -Invoke Get-M365DscSecret -Times 1 -Exactly -ParameterFilter { $Name -eq 'ProjectSettings' }
        Should -Invoke Get-M365DscSecret -Times 0 -Exactly -ParameterFilter { $Name -ne 'ProjectSettings' }
    }

    It 'Displays all selected existing records, including saved application and certificate passwords' {
        $script:selection = 'all'
        . $script:viewer
        foreach ($record in $script:records.Values) { $script:displayed | Should -Contain $record }
        Should -Invoke Get-M365DscSecret -Times 3 -Exactly
    }

    It 'Cancels on Enter without retrieving any record values' {
        $script:confirmation = ''
        . $script:viewer -Name ProjectSettings
        Should -Invoke Get-M365DscSecret -Times 0 -Exactly
        Should -Invoke Close-M365DscSecretStore -Times 1 -Exactly
    }

    It 'Labels application bindings as IDs and explicitly reports that no client secret is stored' {
        $id = '11111111-2222-3333-4444-555555555555'
        $script:records['Application/Dev/Automation'] = $id
        . $script:viewer -Name 'Application/Dev/Automation'
        $script:displayed | Should -Contain $id
        $script:displayed | Should -Contain "`n--- Application/Dev/Automation [Application ID only - no client secret stored] ---"
        Should -Invoke Write-Warning -Times 1 -Exactly -ParameterFilter { $Message -like '*not an ApplicationSecret*does not create or store client secrets*' }
        Should -Invoke Get-M365DscSecret -Times 1 -Exactly -ParameterFilter { $Name -eq 'Application/Dev/Automation' }
    }

    It 'Distinguishes IDs, certificate passwords and credential records before disclosure' {
        $script:records['Application/Dev/Automation'] = '11111111-2222-3333-4444-555555555555'
        $script:confirmation = 'CANCEL'
        . $script:viewer
        $script:displayed | Should -Contain '[1] Application/Dev/Automation [Application ID only - no client secret stored]'
        $script:displayed | Should -Contain '[2] Certificate/Dev/Automation [Certificate PFX password - not a client secret]'
        $script:displayed | Should -Contain '[4] ProjectSettings [Project credentials JSON - PAT and worker password]'
        Should -Invoke Get-M365DscSecret -Times 0 -Exactly
    }

    It 'Retries invalid selection and confirmation without exposing credentials early' {
        $script:selection = 'invalid'
        $script:confirmation = 'invalid'
        Mock Read-Host {
            param($Prompt)
            if ($Prompt -like 'Input retry:*') { return '1' }
            if ($Prompt -like 'Select a secret record*') {
                $result = $script:selection
                $script:selection = '2'
                return $result
            }
            $result = $script:confirmation
            $script:confirmation = 'REVEAL'
            return $result
        }
        . $script:viewer
        Should -Invoke Get-M365DscSecret -Times 1 -Exactly -ParameterFilter { $Name -eq 'Environment/Dev' }
        Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $Prompt -like 'Input retry:*' }
    }

    It 'Rejects unavailable records before reading any selected value' {
        { . $script:viewer -Name ProjectSettings,Missing } | Should -Throw '*not available*'
        Should -Invoke Get-M365DscSecret -Times 0 -Exactly
    }

    It 'Surfaces retrieval errors and closes the session it opened' {
        Mock Get-M365DscSecret { throw 'Synthetic record retrieval failure.' }
        { . $script:viewer -Name ProjectSettings } | Should -Throw '*Synthetic record retrieval failure*'
        Should -Invoke Close-M365DscSecretStore -Times 1 -Exactly
        $script:displayed | Should -Not -Contain $script:records.ProjectSettings
    }

    It 'Preserves a previously unlocked session' {
        $global:M365DscKdbxStore = @{ Path = 'synthetic-existing-store' }
        . $script:viewer -Name ProjectSettings
        Should -Invoke Close-M365DscSecretStore -Times 0 -Exactly
        $global:M365DscKdbxStore.Path | Should -Be synthetic-existing-store
    }

    It 'Closes an owned session when the operator exits the selection prompt' {
        $script:selection = 'exit'
        { . $script:viewer } | Should -Throw '*Input cancelled*'
        Should -Invoke Get-M365DscSecret -Times 0 -Exactly
        Should -Invoke Close-M365DscSecretStore -Times 1 -Exactly
    }
}

Describe 'Terminal viewer against a synthetic encrypted database' {
    It 'Runs as a standalone script without creating, migrating or modifying stored records' {
        $path = Join-Path $TestDrive 'viewer\operator.kdbx'
        $previousPath = $env:M365DSC_SECRET_STORE
        $password = ConvertTo-SecureString 'synthetic-viewer-passphrase' -AsPlainText -Force
        $project = '{"PersonalAccessToken":"synthetic-only-pat","BuildAgents":{"Password":"synthetic-only-password"},"LegacySetting":"preserve-this"}'
        try {
            Open-M365DscSecretStore -Path $path -Password $password -Create
            $value = ConvertTo-SecureString $project -AsPlainText -Force
            try { Set-M365DscSecret -Name ProjectSettings -Value $value }
            finally { $value.Dispose() }
            Close-M365DscSecretStore
            $beforeHash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
            Mock Read-Host -ModuleName Store {
                param($Prompt, [switch]$AsSecureString)
                if ($AsSecureString) {
                    return ConvertTo-SecureString 'synthetic-viewer-passphrase' -AsPlainText -Force
                }
                throw "Unexpected store prompt: $Prompt"
            }
            Mock Read-Host {
                param($Prompt, [switch]$AsSecureString)
                if ($AsSecureString) {
                    return ConvertTo-SecureString 'synthetic-viewer-passphrase' -AsPlainText -Force
                }
                if ($Prompt -like 'Reveal plaintext*') { return 'REVEAL' }
                return 'all'
            }
            $messages = @(& $script:viewer -Path $path 6>&1 3>$null)
            @($messages | ForEach-Object { $_.ToString() }) | Should -Contain $project
            @($messages | Where-Object { $_ -isnot [Management.Automation.InformationRecord] }) | Should -BeNullOrEmpty
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash | Should -BeExactly $beforeHash
            $global:M365DscKdbxStore | Should -BeNullOrEmpty
            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Select an option*' -or $Prompt -like 'New KDBX*' }
            Should -Invoke Read-Host -ModuleName Store -Times 1 -Exactly -ParameterFilter { $AsSecureString }
        }
        finally {
            Close-M365DscSecretStore
            $password.Dispose()
            $env:M365DSC_SECRET_STORE = $previousPath
        }
    }
}
