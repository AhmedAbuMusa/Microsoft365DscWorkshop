<#
.SYNOPSIS
    Reveals selected KDBX record values locally after explicit confirmation.
.DESCRIPTION
    Unlocks the configured operator database and displays selected records as plaintext
    in the terminal. Never run through bootstrap logging, transcripts, recordings,
    CI, or chat tools. No plaintext files, clipboard entries, or Git commits are written.
    Certificate records display their passwords, not their binary PFX attachments.
    Application records contain application IDs, not client secrets.
.EXAMPLE
    & '.\lab\Secrets\Kdbx\Show Operator Secrets.ps1' -Name ProjectSettings
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = 'Preserve an existing unlocked operator session; close only a session opened here.')]
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()][string[]]$Name,
    [string]$Path
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\..\InteractiveInput.ps1"
$alreadyOpen = [bool]$global:M365DscKdbxStore
$previousModulePath = $env:PSModulePath
$previousStorePath = $env:M365DSC_SECRET_STORE
$storeImported = $false
function Get-OperatorRecordLabel
{
    param([string]$RecordName)
    switch -CaseSensitive -Regex ($RecordName)
    {
        '^Application/' { return 'Application ID only - no client secret stored' }
        '^Certificate/' { return 'Certificate PFX password - not a client secret' }
        '^Environment/' { return 'Environment metadata JSON' }
        '^ProjectSettings$' { return 'Project credentials JSON - PAT and worker password' }
        default { return 'Stored record value' }
    }
}
try
{
    $requiredModulesPath = Join-Path $PSScriptRoot '..\..\..\output\RequiredModules'
    if (Test-Path -LiteralPath $requiredModulesPath -PathType Container)
    {
        $env:PSModulePath += [IO.Path]::PathSeparator + $requiredModulesPath
    }
    Import-Module "$PSScriptRoot\Store.psm1" -ErrorAction Stop
    $storeImported = $true
    Write-Warning 'Plaintext secrets will be visible in terminal scrollback. Do not use transcripts, recordings, redirection, bootstrap logging, CI, or chat tools. Never paste the output into chat or Git.'
    if ($Path) { Open-M365DscSecretStore -Path $Path -ExistingOnly }
    else { Open-M365DscSecretStore -ExistingOnly }
    $available = @(Get-M365DscSecretName)
    if (-not $available.Count) { throw 'The selected KDBX database contains no operator records to display.' }
    if (-not $Name)
    {
        for ($index = 0; $index -lt $available.Count; $index++)
        {
            $label = Get-OperatorRecordLabel -RecordName $available[$index]
            Write-Host "[$($index + 1)] $($available[$index]) [$label]" -ForegroundColor Cyan
        }
        $selection = Read-M365DscValidatedInput -Prompt 'Select a secret record by number, exact name, or all' `
            -Rules "Choose 1-$($available.Count), an exact case-sensitive record name, or all." -Validate {
                param($Value)
                if ($available -ccontains $Value -or $Value -eq 'all') { return }
                $number = 0
                if (-not [int]::TryParse($Value, [ref]$number) -or $number -lt 1 -or $number -gt $available.Count)
                {
                    'Choose a displayed number, exact record name, or all.'
                }
            }
        $Name = if ($available -ccontains $selection) { @($selection) }
            elseif ($selection -eq 'all') { $available }
            else { @($available[[int]$selection - 1]) }
    }
    foreach ($recordName in $Name)
    {
        if ($available -cnotcontains $recordName)
        {
            throw "KDBX record '$recordName' is not available. Run without -Name to select from the stored records."
        }
    }
    $confirmation = Read-M365DscValidatedInput -Prompt "Reveal plaintext for $($Name -join ', ')? Type REVEAL or press Enter to cancel" `
        -Rules 'Type REVEAL to display plaintext in terminal scrollback, or CANCEL to stop. Enter cancels.' `
        -DefaultValue CANCEL -Validate {
            param($Value)
            if ($Value -notin 'REVEAL','CANCEL') { 'Type REVEAL or CANCEL; Enter cancels.' }
        }
    if ($confirmation -eq 'CANCEL')
    {
        Write-Host 'Cancelled. No record values were read or displayed.' -ForegroundColor DarkGray
        return
    }
    foreach ($recordName in $Name)
    {
        $value = Get-M365DscSecret -Name $recordName
        try
        {
            $plaintext = [Net.NetworkCredential]::new('', $value).Password
            $label = Get-OperatorRecordLabel -RecordName $recordName
            Write-Host "`n--- $recordName [$label] ---" -ForegroundColor Yellow
            if ($recordName -clike 'Application/*')
            {
                Write-Warning 'This record is an application ID binding, not an ApplicationSecret. KDBX application registration uses certificate authentication and does not create or store client secrets.'
            }
            Write-Host $plaintext
        }
        finally
        {
            $plaintext = $null
            $value.Dispose()
        }
    }
}
finally
{
    try
    {
        if ($storeImported -and -not $alreadyOpen) { Close-M365DscSecretStore }
    }
    finally
    {
        $env:PSModulePath = $previousModulePath
        $env:M365DSC_SECRET_STORE = $previousStorePath
    }
}
