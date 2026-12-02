BeforeAll {
    . "$PSScriptRoot\..\..\lab\InteractiveInput.ps1"
}
Describe 'Validated interactive input' {
    BeforeEach {
        $messages = [Collections.Generic.List[string]]::new()
        Mock Write-Host { $messages.Add([string]$Object) }
        Mock Write-Warning { $messages.Add([string]$Message) }
        Mock Read-Host { throw "Unexpected prompt: $Prompt" }
    }
    It 'Explains the rules and retries invalid input and invalid retry choices before accepting a valid value' {
        $answers = [Collections.Generic.Queue[string]]::new()
        foreach ($value in 'invalid','2') { $answers.Enqueue($value) }
        $retry = [Collections.Generic.Queue[string]]::new()
        foreach ($value in 'invalid','1') { $retry.Enqueue($value) }
        Mock Read-Host { $answers.Dequeue() } -ParameterFilter { $Prompt -eq 'Number' }
        Mock Read-Host { $retry.Dequeue() } -ParameterFilter { $Prompt -like 'Input retry:*' }
        Read-M365DscValidatedInput -Prompt Number -Rules 'Choose 1 or 2.' -Validate {
            param($Value) if ($Value -notin '1','2') { 'Only 1 or 2 is valid.' }
        } | Should -Be '2'
        $messages[0] | Should -Match '^Input rules: Choose 1 or 2.*q/quit/exit'
        $messages | Should -Contain 'Only 1 or 2 is valid.'
        Should -Invoke Read-Host -Times 2 -Exactly -ParameterFilter { $Prompt -eq 'Number' }
    }
    It 'Cancels instead of returning an invalid value or applying a default' -ForEach @(
        @{ Answer = 'q' }, @{ Answer = 'exit' }
    ) {
        Mock Read-Host { $Answer }
        { Read-M365DscValidatedInput -Prompt Name -Rules 'Enter a non-empty name.' -DefaultValue default } |
            Should -Throw '*Input cancelled*'
    }
    It 'Offers cancellation after failed secret validation without revealing the secret' {
        Mock Read-Host { ConvertTo-SecureString 'synthetic-private-input' -AsPlainText -Force } -ParameterFilter { $AsSecureString }
        Mock Read-Host { '2' } -ParameterFilter { $Prompt -like 'Input retry:*' }
        { Read-M365DscValidatedInput -Prompt Secret -Rules 'Must pass validation.' -AsSecureString -Validate { 'The value is invalid.' } } |
            Should -Throw '*Input cancelled*'
        ($messages -join "`n") | Should -Not -Match 'synthetic-private-input'
        Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $AsSecureString }
    }
    It 'Does not hide an unexpected validator failure in a retry loop' {
        Mock Read-Host { 'valid-input' }
        { Read-M365DscValidatedInput -Prompt Name -Rules 'Enter a name.' -Validate { throw 'Synthetic unexpected failure' } } |
            Should -Throw '*Synthetic unexpected failure*'
        Should -Invoke Read-Host -Times 0 -ParameterFilter { $Prompt -like 'Input retry:*' }
    }
    It 'Requires explicit branch selection and retries empty, invalid, and fully qualified names' {
        $answers = [Collections.Generic.Queue[string]]::new()
        foreach ($value in '', 'bad branch', 'refs/heads/main', 'feature/lab') { $answers.Enqueue($value) }
        Mock Read-Host { $answers.Dequeue() } -ParameterFilter { $Prompt -eq 'Pipeline branch' }
        Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Input retry:*' }

        Read-M365DscPipelineBranch | Should -Be 'feature/lab'

        Should -Invoke Read-Host -Times 4 -Exactly -ParameterFilter { $Prompt -eq 'Pipeline branch' }
        Should -Invoke Read-Host -Times 3 -Exactly -ParameterFilter { $Prompt -like 'Input retry:*' }
    }
    It 'Accepts an explicit branch without prompting or consulting the checkout branch' {
        Read-M365DscPipelineBranch -Branch 'ahmed/deltareport-2x' | Should -Be 'ahmed/deltareport-2x'
        Should -Invoke Read-Host -Times 0 -Exactly
    }
    It 'Checks the worker password threshold and character-class requirement for <PasswordText>' -ForEach @(
        @{ PasswordText = 'Abcdefghij12'; Valid = $true }
        @{ PasswordText = 'Abcdefghij1'; Valid = $false }
        @{ PasswordText = 'abcdefghij12'; Valid = $false }
        @{ PasswordText = 'ABCDEFghij!#'; Valid = $true }
    ) {
        $secret = ConvertTo-SecureString $PasswordText -AsPlainText -Force
        try {
            $errorMessage = Get-M365DscBuildAgentPasswordValidationError -Password $secret
            if ($Valid) { $errorMessage | Should -BeNullOrEmpty }
            else { $errorMessage | Should -Match '12 characters.*uppercase.*lowercase.*digits.*symbols' }
        } finally { $secret.Dispose() }
    }
    It 'Returns actionable PAT validation errors without leaking response details for HTTP <Status>' -ForEach @(
        @{ Status = 401; Expected = 'rejected.*expiration' }
        @{ Status = 403; Expected = 'lacks permission.*organization access' }
        @{ Status = 503; Expected = 'connectivity/service availability' }
    ) {
        $secret = ConvertTo-SecureString 'synthetic-pat-not-for-output' -AsPlainText -Force
        Mock Invoke-RestMethod {
            throw [Net.Http.HttpRequestException]::new('synthetic-pat-not-for-output', $null, [Net.HttpStatusCode]$Status)
        }
        try {
            $errorMessage = Get-M365DscAzureDevOpsPatValidationError -OrganizationName synthetic-org -PersonalAccessToken $secret
            $errorMessage | Should -Match $Expected
            $errorMessage | Should -Not -Match 'synthetic-pat-not-for-output'
        } finally { $secret.Dispose() }
    }
}
