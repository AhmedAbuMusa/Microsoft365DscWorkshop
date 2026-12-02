function Confirm-M365DscInputRetry
{
    param([Parameter(Mandatory)][string]$Message)
    Write-Warning $Message
    while ($true)
    {
        $choice = (Read-Host -Prompt 'Input retry: [1] Retry (Enter) [2] Cancel; choose 1/Retry or 2/Cancel').Trim()
        if ($choice -in '','1','r','retry') { return }
        if ($choice -in '2','q','quit','exit','cancel')
        {
            throw [OperationCanceledException]::new('Input cancelled by the operator.')
        }
        Write-Warning 'Choose 1/Retry or 2/Cancel. Ctrl+C also cancels.'
    }
}

function Read-M365DscValidatedInput
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][string]$Rules,
        [switch]$AsSecureString,
        [switch]$AllowEmpty,
        [string]$DefaultValue,
        [scriptblock]$Validate,
        $InitialValue
    )
    while ($true)
    {
        Write-Host "Input rules: $Rules Ctrl+C cancels$(if (-not $AsSecureString) { '; q/quit/exit also cancels' })."
        $value = if ($null -ne $InitialValue) { $InitialValue }
            elseif ($AsSecureString) { Read-Host -Prompt $Prompt -AsSecureString }
            else { (Read-Host -Prompt $Prompt).Trim() }
        $InitialValue = $null
        $accepted = $false
        try
        {
            if (-not $AsSecureString -and $value -in 'q','quit','exit')
            {
                throw [OperationCanceledException]::new('Input cancelled by the operator.')
            }
            if (-not $AsSecureString -and -not $value -and $PSBoundParameters.ContainsKey('DefaultValue'))
            {
                $value = $DefaultValue
            }
            $validationError = if (($AsSecureString -and $value.Length -eq 0) -or
                (-not $AsSecureString -and [string]::IsNullOrWhiteSpace($value) -and -not $AllowEmpty))
            {
                'A non-empty value is required.'
            }
            elseif ($Validate) { & $Validate $value }
            if ($validationError)
            {
                Confirm-M365DscInputRetry -Message $validationError
                continue
            }
            $accepted = $true
            return $value
        }
        finally
        {
            if ($AsSecureString -and -not $accepted -and $value) { $value.Dispose() }
        }
    }
}

function Read-M365DscPipelineBranch
{
    param([string]$Branch)

    $parameters = @{
        Prompt = 'Pipeline branch'
        Rules = 'Enter the existing Azure DevOps branch short name, for example main or feature/lab. No branch is selected automatically.'
        Validate = {
            param($Value)
            if ($Value.StartsWith('refs/'))
            {
                return 'Enter a short branch name without refs/heads/.'
            }
            & git check-ref-format --branch $Value 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0)
            {
                'Enter a valid Git branch name, for example main or feature/lab.'
            }
        }
    }
    if ($Branch) { $parameters.InitialValue = $Branch }
    Read-M365DscValidatedInput @parameters
}

function Get-M365DscBuildAgentPasswordValidationError
{
    param([Parameter(Mandatory)][securestring]$Password)
    $plainPassword = [Net.NetworkCredential]::new('', $Password).Password
    try
    {
        $classes = @([bool]($plainPassword -cmatch '[A-Z]'), [bool]($plainPassword -cmatch '[a-z]'),
            [bool]($plainPassword -match '\d'), [bool]($plainPassword -match '[^A-Za-z0-9]')).Where({ $_ }).Count
        if ($Password.Length -lt 12 -or $classes -lt 3)
        {
            return 'Use at least 12 characters, including at least three of: uppercase letters, lowercase letters, digits, and symbols.'
        }
    }
    finally { $plainPassword = $null }
}

function Get-M365DscAzureDevOpsPatValidationError
{
    param(
        [Parameter(Mandatory)][string]$OrganizationName,
        [Parameter(Mandatory)][securestring]$PersonalAccessToken
    )
    if ($PersonalAccessToken.Length -eq 0) { return 'A non-empty Azure DevOps PAT is required.' }
    $plainToken = [Net.NetworkCredential]::new('', $PersonalAccessToken).Password
    $authorization = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(":$plainToken"))
    try
    {
        Invoke-RestMethod -Uri "https://dev.azure.com/$OrganizationName/_apis/projects?api-version=7.1" `
            -Headers @{ Authorization = "Basic $authorization" } -TimeoutSec 30 -ErrorAction Stop | Out-Null
    }
    catch [Net.Http.HttpRequestException], [Threading.Tasks.TaskCanceledException], [Net.WebException]
    {
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode }
            elseif ($_.Exception.StatusCode) { [int]$_.Exception.StatusCode } else { 0 }
        switch ($status)
        {
            401 { return "The PAT was rejected by '$OrganizationName'. Check its value, organization, and expiration." }
            403 { return "The PAT lacks permission to list projects in '$OrganizationName'. Check its permissions and organization access." }
            default { return "Could not validate the PAT for '$OrganizationName' (HTTP status $status). Check connectivity/service availability before retrying." }
        }
    }
    finally { $plainToken = $null; $authorization = $null }
}

function Test-M365DscInputCancellation
{
    param([Parameter(Mandatory)][Management.Automation.ErrorRecord]$ErrorRecord)
    $exception = $ErrorRecord.Exception
    while ($exception)
    {
        if ($exception -is [OperationCanceledException] -and $exception.Message -like 'Input cancelled*') { return $true }
        $exception = $exception.InnerException
    }
    return $false
}
