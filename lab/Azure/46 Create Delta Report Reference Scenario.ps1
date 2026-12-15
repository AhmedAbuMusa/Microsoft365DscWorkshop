#Requires -Version 7.0
<#
    .SYNOPSIS
        Creates an isolated, report-only Conditional Access comparison scenario.

    .DESCRIPTION
        Run once in each lab tenant, or use -AllConfiguredTenants to process Dev,
        Test, and Prod from source\Global\Azure.yml. Creates an empty security group, an application
        registration, its service principal, and a report-only policy referring to
        that group's object ID and the application's client ID. The policy name is
        the same in each tenant, but the client application condition varies by
        environment. No users, credentials, or permissions are added.

        A local journal records created object IDs. If a request fails, do
        not blindly retry: inspect the journal and the tenant for partial objects.
        Delete the test policy, service principal, application, and group manually
        when the scenario is no longer needed.

        Requires PowerShell 7, Microsoft.Graph.Authentication, Conditional Access
        licensing, and delegated admin consent to Group.ReadWrite.All,
        Application.ReadWrite.All, Policy.Read.All, and Policy.ReadWrite.ConditionalAccess
        in each lab tenant.
        The all-tenants option also requires powershell-yaml and reads Microsoft's
        public OpenID metadata to resolve the configured tenant domains to IDs.

    .EXAMPLE
        & '.\lab\Azure\46 Create Delta Report Reference Scenario.ps1' -WhatIf

    .EXAMPLE
        & '.\lab\Azure\46 Create Delta Report Reference Scenario.ps1' `
            -EnvironmentName Dev -TenantId '<lab-tenant-guid>'

    .EXAMPLE
        & '.\lab\Azure\46 Create Delta Report Reference Scenario.ps1' -AllConfiguredTenants
#>

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High', DefaultParameterSetName = 'Single')]
param (
    [Parameter(ParameterSetName = 'Single')]
    [string]$EnvironmentName,
    [Parameter(ParameterSetName = 'Single')]
    [string]$TenantId,
    [Parameter(ParameterSetName = 'Single')]
    [string]$ResumeJournalPath,
    [Parameter(Mandatory = $true, ParameterSetName = 'All')]
    [switch]$AllConfiguredTenants
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\InteractiveInput.ps1"

if ($AllConfiguredTenants)
{
    Import-Module -Name powershell-yaml -ErrorAction Stop
    $azurePath = Join-Path -Path $PSScriptRoot -ChildPath '..\..\source\Global\Azure.yml'
    $azure = Get-Content -LiteralPath $azurePath -Raw -ErrorAction Stop | ConvertFrom-Yaml -ErrorAction Stop
    $targets = foreach ($name in 'Dev', 'Test', 'Prod')
    {
        $domain = [string]$azure.Environments[$name].AzTenantName
        if ($domain -notmatch '^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$')
        {
            throw "Azure.yml does not contain a valid tenant domain for $name."
        }
        Write-Host "Resolving $name tenant domain $domain."
        $metadataUri = "https://login.microsoftonline.com/$domain/v2.0/.well-known/openid-configuration"
        $metadata = Invoke-RestMethod -Uri $metadataUri -TimeoutSec 30 -ErrorAction Stop
        $tenantGuid = [guid]::Empty
        if ($metadata.issuer -notmatch '^https://login\.microsoftonline\.com/([0-9a-fA-F-]{36})/v2\.0$' -or
            -not [guid]::TryParseExact($Matches[1], 'D', [ref]$tenantGuid) -or $tenantGuid -eq [guid]::Empty)
        {
            throw "Microsoft Entra returned an invalid tenant issuer for $name."
        }
        [pscustomobject]@{
            EnvironmentName = $name
            TenantId = $tenantGuid.ToString()
        }
    }
    if (@($targets.TenantId | Select-Object -Unique).Count -ne $targets.Count)
    {
        throw 'Multiple configured environments resolve to the same tenant. No test objects were created.'
    }
    $journalRoot = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Microsoft365DSC\DeltaReferenceScenario'
    foreach ($target in $targets)
    {
        $incomplete = @()
        $complete = @()
        if (Test-Path -LiteralPath $journalRoot)
        {
            foreach ($file in Get-ChildItem -LiteralPath $journalRoot -Filter "scenario-$($target.EnvironmentName)-*.json")
            {
                $candidate = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json -AsHashtable
                if ($candidate.TenantId -ne $target.TenantId -or -not $candidate.Objects.Group -or
                    -not $candidate.Objects.Application -or -not $candidate.Objects.ServicePrincipal)
                {
                    continue
                }
                if ($candidate.Objects.ConditionalAccessPolicy)
                {
                    $complete += $file.FullName
                }
                else
                {
                    $incomplete += $file.FullName
                }
            }
        }
        if ($complete.Count -and -not $incomplete.Count)
        {
            Write-Host "Skipping $($target.EnvironmentName): the scenario is already complete per '$($complete[0])'."
            continue
        }
        if ($incomplete.Count -gt 1)
        {
            throw "Multiple incomplete journals exist for $($target.EnvironmentName). Inspect them in '$journalRoot' and run the single-tenant mode with -ResumeJournalPath for the correct one."
        }
        if ($incomplete.Count)
        {
            Write-Host "Resuming the incomplete $($target.EnvironmentName) scenario from '$($incomplete[0])'."
            & $PSCommandPath -EnvironmentName $target.EnvironmentName -TenantId $target.TenantId -ResumeJournalPath $incomplete[0]
        }
        else
        {
            & $PSCommandPath -EnvironmentName $target.EnvironmentName -TenantId $target.TenantId
        }
    }
    return
}

$initialEnvironment = if ($PSBoundParameters.ContainsKey('EnvironmentName')) { $EnvironmentName } else { $null }
$initialTenantId = if ($PSBoundParameters.ContainsKey('TenantId')) { $TenantId } else { $null }
$EnvironmentName = Read-M365DscValidatedInput -Prompt 'Lab environment (Dev, Test, or Prod)' `
    -Rules 'Choose Dev, Test, or Prod.' -InitialValue $initialEnvironment -Validate {
        param (
            [Parameter()]
            $Value
        )
        if ($Value -notin 'Dev', 'Test', 'Prod') { 'Choose Dev, Test, or Prod.' }
    }
$TenantId = Read-M365DscValidatedInput -Prompt 'Lab tenant ID (GUID)' `
    -Rules 'Enter the tenant ID of the selected lab environment.' -InitialValue $initialTenantId -Validate {
        param (
            [Parameter()]
            $Value
        )
        $parsed = [guid]::Empty
        if (-not [guid]::TryParse($Value, [ref]$parsed) -or $parsed -eq [guid]::Empty)
        {
            'Enter a non-empty tenant GUID.'
        }
    }
$TenantId = ([guid]$TenantId).ToString()
$clientType = switch ($EnvironmentName)
{
    'Dev' { 'all' }
    'Test' { 'browser' }
    'Prod' { 'mobileAppsAndDesktopClients' }
}
$testName = 'M365DSC-DeltaReferenceValidation'

if (-not $PSCmdlet.ShouldProcess("$EnvironmentName lab tenant $TenantId",
        "Create an empty test group, test application and service principal, and report-only policy ($clientType)"))
{
    if (-not $WhatIfPreference)
    {
        throw [OperationCanceledException]::new('Operation cancelled by the operator. No test objects were created in this tenant.')
    }
    return
}

Import-Module -Name Microsoft.Graph.Authentication -ErrorAction Stop
if (Get-MgContext)
{
    throw 'An existing Microsoft Graph context is active. Run this script in a new PowerShell 7 process so the existing session is not replaced.'
}

function Get-GraphCollection
{
    param (
        [Parameter(Mandatory = $true)]
        [string]$Uri
    )

    do
    {
        $parsedUri = [uri]$Uri
        if ($parsedUri.Scheme -ne 'https' -or $parsedUri.Host -ne 'graph.microsoft.com')
        {
            throw 'Microsoft Graph returned an unexpected collection continuation URL.'
        }
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -ErrorAction Stop
        if ($null -eq $page.value)
        {
            throw "Microsoft Graph returned an invalid collection response for '$($parsedUri.AbsolutePath)'."
        }
        $page.value
        $Uri = $page.'@odata.nextLink'
    }
    while ($Uri)
}

function Save-ScenarioJournal
{
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Data
    )
    $Data | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Path -Encoding utf8 -ErrorAction Stop
}

function New-ScenarioObject
{
    param (
        [Parameter(Mandatory = $true)]
        [string]$Kind,
        [Parameter(Mandatory = $true)]
        [string]$Uri,
        [Parameter(Mandatory = $true)]
        [hashtable]$Body,
        [Parameter(Mandatory = $true)]
        [string]$JournalPath,
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Journal,
        [Parameter()]
        [string]$RetryPattern,
        [Parameter()]
        [int]$MaxAttempts = 1
    )

    $Journal.Pending = $Kind
    Save-ScenarioJournal -Path $JournalPath -Data $Journal
    $attempt = 0
    while ($true)
    {
        $attempt++
        try
        {
            $result = Invoke-MgGraphRequest -Method POST -Uri $Uri -Body ($Body | ConvertTo-Json -Depth 12 -Compress) `
                -ContentType 'application/json' -ErrorAction Stop
            break
        }
        catch
        {
            # Only retry a specific validation rejection, which means nothing was created.
            if ($RetryPattern -and $attempt -lt $MaxAttempts -and
                "$($_.Exception.Message) $($_.ErrorDetails.Message)" -match $RetryPattern)
            {
                Write-Host "Microsoft Entra has not yet replicated a referenced object; waiting 10 seconds (attempt $attempt of $MaxAttempts)."
                Start-Sleep -Seconds 10
                continue
            }
            throw
        }
    }
    $objectId = [guid]::Empty
    if (-not [guid]::TryParse([string]$result.id, [ref]$objectId) -or $objectId -eq [guid]::Empty)
    {
        throw "Graph did not return a valid ID for $Kind. Inspect the tenant and journal before retrying."
    }
    $Journal.Objects[$Kind] = [string]$result.id
    $Journal.Pending = $null
    Save-ScenarioJournal -Path $JournalPath -Data $Journal
    Write-Host "Created $Kind. Its ID is recorded in the local journal."
    return $result
}

$connected = $false
$journalPath = $null
try
{
    Write-Host "Follow the device-code sign-in instructions for the $EnvironmentName tenant."
    Connect-MgGraph -TenantId $TenantId -Scopes @(
        'Group.ReadWrite.All',
        'Application.ReadWrite.All',
        'Policy.Read.All',
        'Policy.ReadWrite.ConditionalAccess'
    ) -UseDeviceCode -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Host
    $connected = $true
    $context = Get-MgContext
    if (-not $context -or $context.AuthType -ne 'Delegated' -or
        [string]$context.TenantId -ne $TenantId)
    {
        throw 'The authenticated Graph context is not delegated to the requested tenant. No test objects were created.'
    }

    $collections = @(
        @{
            Name = 'group'
            Uri = 'https://graph.microsoft.com/v1.0/groups?$select=id,displayName'
        },
        @{
            Name = 'application'
            Uri = 'https://graph.microsoft.com/v1.0/applications?$select=id,displayName'
        },
        @{
            Name = 'service principal'
            Uri = 'https://graph.microsoft.com/v1.0/servicePrincipals?$select=id,displayName'
        },
        @{
            Name = 'Conditional Access policy'
            Uri = 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies'
        }
    )
    $resuming = $PSBoundParameters.ContainsKey('ResumeJournalPath')
    if ($resuming)
    {
        $collections = @($collections | Where-Object { $_.Name -eq 'Conditional Access policy' })
    }
    foreach ($collection in $collections)
    {
        $matches = @(Get-GraphCollection -Uri $collection.Uri | Where-Object { $_.displayName -eq $testName })
        if ($matches.Count)
        {
            throw "A $($collection.Name) named '$testName' already exists. Inspect it before retrying; no objects were created by this run."
        }
    }

    Write-Host "Account: $($context.Account)"
    Write-Host "Target: $EnvironmentName lab tenant $TenantId"
    Write-Host "Create '$testName': empty group, application without credentials, service principal, and report-only policy."
    Write-Host "The policy targets only that group and application; its client condition is '$clientType'."
    $confirmation = Read-M365DscValidatedInput -Prompt 'Type CREATE to continue, or CANCEL to stop' `
        -Rules 'CREATE creates the four test objects; CANCEL stops without creating them.' -Validate {
            param (
                [Parameter()]
                $Value
            )
            if ($Value -notin 'CREATE', 'CANCEL') { 'Choose CREATE or CANCEL.' }
        }
    if ($confirmation -ne 'CREATE')
    {
        throw [OperationCanceledException]::new('Input cancelled by the operator. No test objects were created.')
    }

    if ($resuming)
    {
        $journalPath = (Resolve-Path -LiteralPath $ResumeJournalPath -ErrorAction Stop).ProviderPath
        $journal = Get-Content -LiteralPath $journalPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable
        if ($journal.TenantId -ne $TenantId -or $journal.Environment -ne $EnvironmentName -or
            $journal.DisplayName -ne $testName -or $journal.Pending -notin $null, '', 'ConditionalAccessPolicy' -or
            -not $journal.Objects.Group -or -not $journal.Objects.Application -or
            -not $journal.Objects.ServicePrincipal -or $journal.Objects.ConditionalAccessPolicy -or
            -not $journal.ApplicationClientId)
        {
            throw 'The journal does not describe an incomplete scenario for this environment and tenant. No test objects were created.'
        }
        $group = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/groups/$($journal.Objects.Group)" -ErrorAction Stop
        $application = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/applications/$($journal.Objects.Application)" -ErrorAction Stop
        $servicePrincipal = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/$($journal.Objects.ServicePrincipal)" -ErrorAction Stop
        if ($group.displayName -ne $testName -or $application.displayName -ne $testName -or
            $application.appId -ne $journal.ApplicationClientId -or $servicePrincipal.appId -ne $application.appId)
        {
            throw 'The journal objects do not match the tenant. Inspect the tenant and journal; nothing new was created.'
        }
        Write-Host "Resuming with the existing group, application, and service principal; only the policy will be created."
    }
    else
    {
        $journalDirectory = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Microsoft365DSC\DeltaReferenceScenario'
        New-Item -Path $journalDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
        $journalPath = Join-Path -Path $journalDirectory -ChildPath "scenario-$EnvironmentName-$([guid]::NewGuid().ToString('N')).json"
        $journal = [ordered]@{
            SchemaVersion = 1
            Environment = $EnvironmentName
            TenantId = $TenantId
            DisplayName = $testName
            Pending = $null
            Objects = [ordered]@{ }
        }
        Save-ScenarioJournal -Path $journalPath -Data $journal
    }
    Write-Host "Local journal: $journalPath"

    if (-not $resuming)
    {
    $group = New-ScenarioObject -Kind 'Group' -Uri 'https://graph.microsoft.com/v1.0/groups' `
        -Body @{
            displayName = $testName
            description = 'Empty group for the Microsoft365DSC delta report reference test.'
            groupTypes = @()
            mailEnabled = $false
            mailNickname = 'M365DSCDeltaReferenceValidation'
            securityEnabled = $true
        } -JournalPath $journalPath -Journal $journal
    $application = New-ScenarioObject -Kind 'Application' -Uri 'https://graph.microsoft.com/v1.0/applications' `
        -Body @{
            displayName = $testName
            signInAudience = 'AzureADMyOrg'
        } -JournalPath $journalPath -Journal $journal
    $appId = [guid]::Empty
    if (-not [guid]::TryParse([string]$application.appId, [ref]$appId) -or $appId -eq [guid]::Empty)
    {
        throw 'Graph did not return a valid application client ID. Inspect the journal and tenant before retrying.'
    }
    $journal.ApplicationClientId = [string]$application.appId
    Save-ScenarioJournal -Path $journalPath -Data $journal
    $servicePrincipal = New-ScenarioObject -Kind 'ServicePrincipal' -Uri 'https://graph.microsoft.com/v1.0/servicePrincipals' `
        -Body @{
            appId = [string]$application.appId
        } -JournalPath $journalPath -Journal $journal
    if ([string]$servicePrincipal.appId -ne [string]$application.appId)
    {
        throw 'The created service principal does not match the application. Inspect the tenant and journal.'
    }
    }
    $policy = New-ScenarioObject -Kind 'ConditionalAccessPolicy' `
        -Uri 'https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies' `
        -Body @{
            displayName = $testName
            state = 'enabledForReportingButNotEnforced'
            conditions = @{
                clientAppTypes = @($clientType)
                users = @{
                    includeGroups = @([string]$group.id)
                }
                applications = @{
                    includeApplications = @([string]$application.appId)
                }
            }
            grantControls = @{
                operator = 'OR'
                builtInControls = @('mfa')
            }
        } -JournalPath $journalPath -Journal $journal -RetryPattern 'AppPrincipalObjectNotFound|ServicePrincipalNotFound' -MaxAttempts 12
    $actual = Invoke-MgGraphRequest -Method GET `
        -Uri "https://graph.microsoft.com/v1.0/identity/conditionalAccess/policies/$($policy.id)" -ErrorAction Stop
    $members = @(Get-GraphCollection -Uri "https://graph.microsoft.com/v1.0/groups/$($group.id)/members?`$select=id")
    if ($actual.displayName -ne $testName -or $actual.state -ne 'enabledForReportingButNotEnforced' -or
        @($actual.conditions.users.includeGroups).Count -ne 1 -or
        [string]@($actual.conditions.users.includeGroups)[0] -ne [string]$group.id -or
        @($actual.conditions.applications.includeApplications).Count -ne 1 -or
        [string]@($actual.conditions.applications.includeApplications)[0] -ne [string]$application.appId -or
        @($actual.conditions.clientAppTypes).Count -ne 1 -or
        [string]@($actual.conditions.clientAppTypes)[0] -ne $clientType -or $members.Count -ne 0)
    {
        throw 'The created policy or group did not match the requested scenario. Inspect the tenant and journal.'
    }
    Write-Host "Verified the report-only policy, both references, client condition, and empty group in $EnvironmentName."
}
catch
{
    if ($journalPath)
    {
        Write-Warning "The run did not complete. Objects may have been created; inspect the tenant and local journal '$journalPath' before retrying."
    }
    throw
}
finally
{
    if ($connected) { Disconnect-MgGraph -ErrorAction Stop | Out-Null }
}
