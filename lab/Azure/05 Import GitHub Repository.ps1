<#
.SYNOPSIS
    Imports the configured GitHub repository into Azure DevOps and prepares its local checkout.

.DESCRIPTION
    Reads source/Global/ProjectSettings.yml, creates or reuses the configured Azure DevOps
    project and repository, imports GitHub content, and clones it to LocalPath. On every
    run, lists GitHub branches and lets the runner select the pipeline branch, then
    merges that branch into the local checkout and pushes it to
    Azure DevOps without force. Local commits, ProjectSettings.yml, and Azure.yml
    are preserved. Conflicting merges are aborted without changing Azure DevOps.
    When GithubLocalPath is configured, also prepares a separate GitHub source checkout
    on the selected branch and synchronizes validated public configuration there.
    GitHub source updates are fast-forward only; local configuration remains uncommitted
    and is never pushed to GitHub automatically.
    Public configuration and available KDBX identifiers always fill matching workload
    YAML fields. CustomizeWorkload defaults to false: preserve upstream code and workflows.
    Set it to true to enable additional runtime and pipeline adaptations.

.EXAMPLE
    & '.\lab\Azure\05 Import GitHub Repository.ps1'

.NOTES
    Requires PowerShell 7.6.10 or later, Git, restored repository dependencies, and a
    configured source/Global/ProjectSettings.yml.
#>

[CmdletBinding()]
param (
    [string]$Branch
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\PipelineConfiguration.ps1"

if ($PSVersionTable.PSVersion -lt [version]'7.6.10')
{
    throw 'PowerShell 7.6.10 or later is required. Start the script from pwsh, not Windows PowerShell.'
}
if (-not $IsWindows)
{
    throw 'The Azure lab repository import supports Windows only.'
}

$repositoryRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..\..')).Path
$requiredModulesPath = Join-Path -Path $repositoryRoot -ChildPath 'output\RequiredModules'
if ((Test-Path -LiteralPath $requiredModulesPath -PathType Container) -and
    $env:PSModulePath -notlike "*$requiredModulesPath*")
{
    $env:PSModulePath = "$requiredModulesPath;$env:PSModulePath"
}

Import-Module -Name Datum -ErrorAction Stop
Import-Module -Name Datum.ProtectedData -ErrorAction Stop
Import-Module -Name $PSScriptRoot\AzHelpers.psm1 -Force -ErrorAction Stop

$script:GitCommand = Get-Command -Name git -ErrorAction SilentlyContinue
if (-not $script:GitCommand)
{
    throw 'Git is required but was not found on PATH.'
}

function Get-RequiredConfigurationValue
{
    param
    (
        [Parameter(Mandatory)]
        [object]$Configuration,

        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [string]$Path
    )

    $value = $Configuration.$Name
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value) -or [string]$value -match '^<.+>$')
    {
        throw "Set '$Path' in the YAML configuration before running this script."
    }

    $value
}

function Invoke-AzureDevOpsRestMethod
{
    param
    (
        [Parameter(Mandatory)]
        [string]$Uri,

        [Parameter(Mandatory)]
        [ValidateSet('Get', 'Post', 'Delete')]
        [string]$Method,

        [Parameter()]
        [object]$Body
    )

    $request = @{
        Uri     = $Uri
        Method  = $Method
        Headers = @{ Authorization = $script:AuthorizationHeader }
    }
    if ($PSBoundParameters.ContainsKey('Body'))
    {
        $request.ContentType = 'application/json'
        $request.Body = ConvertTo-Json -InputObject $Body -Depth 20
    }

    Invoke-RestMethod @request
}

function Get-AzureDevOpsHttpStatusCode
{
    param
    (
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $response = $ErrorRecord.Exception.Response
    if ($response -and $response.StatusCode)
    {
        return [int]$response.StatusCode
    }

    return 0
}

function Wait-AzureDevOpsOperation
{
    param
    (
        [Parameter(Mandatory)]
        [string]$OperationId,

        [Parameter(Mandatory)]
        [string]$Description
    )

    $operationUri = "https://dev.azure.com/$script:OrganizationName/_apis/operations/$OperationId`?api-version=7.1"
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    for ($attempt = 0; $attempt -lt 180; $attempt++)
    {
        $operation = Invoke-AzureDevOpsRestMethod -Uri $operationUri -Method Get
        if ($operation.status -in @('succeeded', 'completed'))
        {
            return
        }
        if ($operation.status -in @('failed', 'cancelled', 'aborted'))
        {
            throw "$Description failed in Azure DevOps (status: '$($operation.status)')."
        }

        if ($attempt % 3 -eq 0)
        {
            Write-Host "$Description is still in progress (elapsed: $([math]::Floor($stopwatch.Elapsed.TotalSeconds)) seconds)."
        }
        Start-Sleep -Seconds 10
    }

    throw "$Description did not finish within 30 minutes. Check Azure DevOps before retrying."
}

function Get-AzureDevOpsProject
{
    param([string]$Name = $script:ProjectName)

    $encodedProjectName = [Uri]::EscapeDataString($Name)
    $projectUri = "https://dev.azure.com/$script:OrganizationName/_apis/projects/$encodedProjectName`?api-version=7.1"
    try
    {
        Invoke-AzureDevOpsRestMethod -Uri $projectUri -Method Get
    }
    catch
    {
        if ((Get-AzureDevOpsHttpStatusCode -ErrorRecord $_) -eq 404)
        {
            return $null
        }

        throw
    }
}

function Set-AzureDevOpsRecoveryConfiguration
{
    param([Parameter(Mandatory)][string]$ProjectName)

    $defaultPath = "$script:ResolvedLocalPath-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $newPath = Read-M365DscValidatedInput -Prompt "New local checkout directory (Enter: '$defaultPath')" `
        -DefaultValue $defaultPath `
        -Rules 'Use an unused directory outside the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper). Relative paths start at the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) root. The old workload checkout is kept unchanged.' `
        -Validate {
            param($Value)
            try { $candidate = [IO.Path]::GetFullPath($Value, $repositoryRoot) }
            catch [ArgumentException], [NotSupportedException], [IO.PathTooLongException] { return 'Enter a valid directory path.' }
            if ($candidate.Equals($repositoryRoot, [StringComparison]::OrdinalIgnoreCase) -or
                $candidate.StartsWith($repositoryRoot.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))
            {
                return 'Choose a directory outside the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper).'
            }
            if (Test-Path -LiteralPath $candidate) { return 'That path already exists. Choose an unused directory; existing files will not be overwritten.' }
        }
    $newPath = [IO.Path]::GetFullPath($newPath, $repositoryRoot)
    $content = Get-Content -LiteralPath $sourceSettingsPath -Raw -ErrorAction Stop
    foreach ($setting in @{ ProjectName = $ProjectName; LocalPath = $newPath }.GetEnumerator())
    {
        $pattern = "(?m)^$($setting.Key):[^\r\n]*"
        if ([regex]::Matches($content, $pattern).Count -ne 1)
        {
            throw "ProjectSettings.yml must contain exactly one '$($setting.Key)' setting."
        }
        $replacement = "$($setting.Key): '$($setting.Value.Replace("'", "''"))'"
        $content = [regex]::Replace($content, $pattern, [Text.RegularExpressions.MatchEvaluator]{ $replacement })
    }
    [IO.File]::WriteAllText($sourceSettingsPath, $content, [Text.UTF8Encoding]::new($false))
    $script:ProjectName = $ProjectName
    $script:ResolvedLocalPath = $newPath
    Write-Host "[Project recovery] Saved project '$ProjectName' and new checkout '$newPath' in development ProjectSettings.yml. The old local checkout was not changed." -ForegroundColor Yellow
}

function Resolve-AzureDevOpsImportConflict
{
    param([Parameter(Mandatory)][string]$Reason)

    $originalName = $script:ProjectName
    Write-Warning $Reason
    while ($true)
    {
        $choice = Read-M365DscValidatedInput -Prompt (@(
                "Azure DevOps project conflict: $script:OrganizationName/$originalName"
                '  [1] Use a different project name (keep the existing project)'
                '  [2] Append a random two-digit suffix (00-99) to the project name'
                '  [3] Delete the existing Azure DevOps project and recreate it'
                '  [4] Cancel'
                ''
                'Select an option (Enter: Cancel)'
            ) -join [Environment]::NewLine) -DefaultValue '4' `
            -Rules 'Choose 1, 2, 3, or 4. Deletion requires a separate confirmation. Enter cancels.' `
            -Validate { param($Value) if ($Value -notin '1','2','3','4') { 'Choose one of the four displayed options.' } }
        switch ($choice)
        {
            '1' {
                $newName = Read-M365DscValidatedInput -Prompt 'New Azure DevOps project name' `
                    -Rules 'Use 1-64 letters, digits, spaces, periods, underscores, or hyphens; no leading underscore or trailing period. Choose a different, unused name in this organization.' `
                    -Validate {
                        param($Value)
                        if ($Value.Length -gt 64 -or $Value -notmatch '^[A-Za-z0-9. -][A-Za-z0-9._ -]*$' -or $Value.EndsWith('.'))
                        {
                            return 'Use 1-64 supported characters, without a leading underscore or trailing period.'
                        }
                        if ($Value -eq $originalName -or (Get-AzureDevOpsProject -Name $Value))
                        {
                            return "Project '$Value' already exists. Choose an unused project name."
                        }
                    }
                Set-AzureDevOpsRecoveryConfiguration -ProjectName $newName
                return
            }
            '2' {
                if ($originalName.Length -gt 62)
                {
                    Write-Warning 'A two-digit suffix would exceed the 64-character project-name limit. Choose a different name.'
                    continue
                }
                foreach ($suffix in (Get-Random -InputObject (0..99) -Count 100))
                {
                    $newName = $originalName + ('{0:D2}' -f $suffix)
                    if (-not (Get-AzureDevOpsProject -Name $newName))
                    {
                        Write-Host "[Project recovery] Selected unused project name: $newName" -ForegroundColor Cyan
                        Set-AzureDevOpsRecoveryConfiguration -ProjectName $newName
                        return
                    }
                }
                Write-Warning 'All 100 two-digit suffixes are already in use. Choose another project name or cancel.'
            }
            '3' {
                $project = Get-AzureDevOpsProject
                $projectId = [guid]::Empty
                if (-not $project -or -not [guid]::TryParse([string]$project.id, [ref]$projectId))
                {
                    throw 'Could not identify the existing Azure DevOps project by ID. Nothing was deleted.'
                }
                $confirmation = "DELETE $script:OrganizationName/$originalName"
                Write-Warning "Deleting '$script:OrganizationName/$originalName' removes ALL its Azure DevOps repositories, pipelines, boards, and artifacts. Azure VMs, Key Vaults, and local checkouts are NOT deleted."
                $answer = Read-M365DscValidatedInput -Prompt "Type '$confirmation' to delete the project, or press Enter to return to the menu" `
                    -AllowEmpty -Rules "Only the exact, case-sensitive text '$confirmation' confirms deletion. Enter returns without deleting anything." `
                    -Validate { param($Value) if ($Value -and $Value -cne $confirmation) { 'Confirmation did not match. No deletion was requested.' } }
                if (-not $answer) { continue }
                Set-AzureDevOpsRecoveryConfiguration -ProjectName $originalName
                $currentProject = Get-AzureDevOpsProject
                if (-not $currentProject -or [string]$currentProject.id -ne [string]$project.id)
                {
                    throw 'The Azure DevOps project changed after confirmation. Nothing was deleted; rerun to inspect the current project.'
                }
                $deleteUri = "https://dev.azure.com/$script:OrganizationName/_apis/projects/$projectId`?api-version=7.1"
                $operation = Invoke-AzureDevOpsRestMethod -Uri $deleteUri -Method Delete
                if (-not $operation.id) { throw 'Azure DevOps did not return a project-deletion operation ID. Check its state before retrying.' }
                Wait-AzureDevOpsOperation -OperationId $operation.id -Description "Deleting project '$originalName'"
                return
            }
            '4' { throw [OperationCanceledException]::new('Input cancelled by the operator at project conflict recovery.') }
        }
    }
}

function Ensure-AzureDevOpsProject
{
    $project = Get-AzureDevOpsProject
    if ($project)
    {
        if ($project.state -ne 'wellFormed')
        {
            throw "Azure DevOps project '$script:ProjectName' exists but is not ready (state: '$($project.state)')."
        }

        Write-Host "Using existing Azure DevOps project '$script:ProjectName'."
        return
    }

    $createProjectUri = "https://dev.azure.com/$script:OrganizationName/_apis/projects`?api-version=7.1"
    $createProjectBody = @{
        name         = $script:ProjectName
        description  = 'Microsoft365DSC workshop lab'
        visibility   = 'private'
        capabilities = @{
            versioncontrol = @{ sourceControlType = 'Git' }
            processTemplate = @{ templateTypeId = '6b724908-ef14-45cf-84f8-768b5384da45' }
        }
    }
    $operation = Invoke-AzureDevOpsRestMethod -Uri $createProjectUri -Method Post -Body $createProjectBody
    if (-not $operation.id)
    {
        throw "Azure DevOps did not return an operation ID while creating project '$script:ProjectName'."
    }

    Wait-AzureDevOpsOperation -OperationId $operation.id -Description "Creating project '$script:ProjectName'"
}

function Ensure-AzureDevOpsRepository
{
    $encodedProjectName = [Uri]::EscapeDataString($script:ProjectName)
    $repositoriesUri = "https://dev.azure.com/$script:OrganizationName/$encodedProjectName/_apis/git/repositories?api-version=7.1"
    $repositories = (Invoke-AzureDevOpsRestMethod -Uri $repositoriesUri -Method Get).value
    $repository = $repositories | Where-Object name -EQ $script:RepositoryName | Select-Object -First 1
    if (-not $repository)
    {
        $repository = Invoke-AzureDevOpsRestMethod -Uri $repositoriesUri -Method Post -Body @{ name = $script:RepositoryName }
    }

    $importRequestsUri = "https://dev.azure.com/$script:OrganizationName/$encodedProjectName/_apis/git/repositories/$($repository.id)/importRequests"
    $importUri = "$importRequestsUri`?api-version=7.1"
    $imports = (Invoke-AzureDevOpsRestMethod -Uri $importUri -Method Get).value
    $matchingImport = $imports |
        Where-Object { $_.parameters.gitSource.url.TrimEnd('/') -eq $script:GitHubRepositoryUrl.TrimEnd('/') } |
        Select-Object -First 1

    if ($matchingImport)
    {
        if ($matchingImport.status -in @('completed', 'succeeded'))
        {
            Write-Host "Repository '$script:RepositoryName' was already imported from the configured GitHub repository."
            return $true
        }
        if ($matchingImport.status -in @('failed', 'abandoned'))
        {
            Resolve-AzureDevOpsImportConflict -Reason "The previous GitHub import for '$script:RepositoryName' failed (status: '$($matchingImport.status)')."
            return $false
        }

        $importRequestId = $matchingImport.importRequestId
    }
    elseif ($imports)
    {
        Resolve-AzureDevOpsImportConflict -Reason "Repository '$script:RepositoryName' has an import request for a different GitHub source. Existing content will not be overwritten."
        return $false
    }
    elseif ($repository.defaultBranch)
    {
        Resolve-AzureDevOpsImportConflict -Reason "Repository '$script:RepositoryName' already has content but no matching import request. Existing content will not be overwritten."
        return $false
    }
    else
    {
        $importRequest = Invoke-AzureDevOpsRestMethod -Uri $importUri -Method Post -Body @{
            parameters = @{ gitSource = @{ url = $script:GitHubRepositoryUrl } }
        }
        $importRequestId = $importRequest.importRequestId
    }

    if (-not $importRequestId)
    {
        throw "Azure DevOps did not return an import request ID for repository '$script:RepositoryName'."
    }

    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    for ($attempt = 0; $attempt -lt 180; $attempt++)
    {
        $importStatusUri = "$importRequestsUri/$importRequestId`?api-version=7.1"
        $importStatus = Invoke-AzureDevOpsRestMethod -Uri $importStatusUri -Method Get
        if ($importStatus.status -in @('completed', 'succeeded'))
        {
            Write-Host "Imported GitHub source into Azure DevOps repository '$script:RepositoryName'."
            return $true
        }
        if ($importStatus.status -in @('failed', 'abandoned'))
        {
            Resolve-AzureDevOpsImportConflict -Reason "GitHub import into '$script:RepositoryName' failed (status: '$($importStatus.status)')."
            return $false
        }

        if ($attempt % 3 -eq 0)
        {
            Write-Host "GitHub import into '$script:RepositoryName' is still in progress (elapsed: $([math]::Floor($stopwatch.Elapsed.TotalSeconds)) seconds)."
        }
        Start-Sleep -Seconds 10
    }

    throw 'The repository import did not finish within 30 minutes. Check Azure DevOps before retrying.'
}

function Set-GitAuthorizationHeader
{
    param
    (
        [Parameter(Mandatory)]
        [string]$AuthorizationHeader
    )

    $script:GitEnvironmentBackup = @{}
    $countValue = [Environment]::GetEnvironmentVariable('GIT_CONFIG_COUNT', 'Process')
    $count = 0
    if ($countValue -and -not [int]::TryParse($countValue, [ref]$count))
    {
        throw 'GIT_CONFIG_COUNT is set to a non-numeric value. Clear it before running this script.'
    }

    $script:GitEnvironmentBackup.GIT_CONFIG_COUNT = $countValue
    $script:GitEnvironmentBackup.GIT_TERMINAL_PROMPT = [Environment]::GetEnvironmentVariable('GIT_TERMINAL_PROMPT', 'Process')
    $keyName = "GIT_CONFIG_KEY_$count"
    $valueName = "GIT_CONFIG_VALUE_$count"
    $script:GitEnvironmentBackup[$keyName] = [Environment]::GetEnvironmentVariable($keyName, 'Process')
    $script:GitEnvironmentBackup[$valueName] = [Environment]::GetEnvironmentVariable($valueName, 'Process')
    [Environment]::SetEnvironmentVariable($keyName, 'http.https://dev.azure.com/.extraheader', 'Process')
    [Environment]::SetEnvironmentVariable($valueName, $AuthorizationHeader, 'Process')
    [Environment]::SetEnvironmentVariable('GIT_CONFIG_COUNT', [string]($count + 1), 'Process')
    [Environment]::SetEnvironmentVariable('GIT_TERMINAL_PROMPT', '0', 'Process')
}

function Restore-GitAuthorizationHeader
{
    if (-not $script:GitEnvironmentBackup)
    {
        return
    }

    foreach ($name in $script:GitEnvironmentBackup.Keys)
    {
        [Environment]::SetEnvironmentVariable($name, $script:GitEnvironmentBackup[$name], 'Process')
    }
    $script:GitEnvironmentBackup = $null
}

function Test-GitRemoteMatches
{
    param
    (
        [Parameter(Mandatory)]
        [string]$RepositoryPath,

        [Parameter(Mandatory)]
        [string]$ExpectedRemote
    )

    $actualRemote = (& $script:GitCommand.Source -C $RepositoryPath remote get-url origin 2>$null)
    if ($LASTEXITCODE -ne 0)
    {
        return $false
    }

    $actualUri = $null
    $expectedUri = $null
    if (-not [Uri]::TryCreate([string]$actualRemote, [UriKind]::Absolute, [ref]$actualUri) -or
        -not [Uri]::TryCreate($ExpectedRemote, [UriKind]::Absolute, [ref]$expectedUri))
    {
        return $false
    }

    $actualPath = [Uri]::UnescapeDataString($actualUri.AbsolutePath).TrimEnd('/')
    $expectedPath = [Uri]::UnescapeDataString($expectedUri.AbsolutePath).TrimEnd('/')
    return $actualUri.Scheme -eq $expectedUri.Scheme -and
        $actualUri.Host -eq $expectedUri.Host -and $actualPath -eq $expectedPath
}

function Copy-WorkshopConfiguration
{
    param
    (
        [Parameter(Mandatory)]
        [string]$SourceRoot,

        [Parameter(Mandatory)]
        [string]$TargetRoot
    )

    Sync-M365DscPipelinePublicConfiguration -SourceRoot $SourceRoot -TargetRoot $TargetRoot -IncludeMetadata
}

function Invoke-RepositoryGit
{
    param
    (
        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    $result = & $script:GitCommand.Source @Arguments
    if ($LASTEXITCODE -ne 0)
    {
        $command = if ($Arguments[0] -eq '-C') { $Arguments[2] } else { $Arguments[0] }
        throw "Repository synchronization Git command '$command' failed with exit code $LASTEXITCODE."
    }
    return $result
}

function Get-GitHubRepositoryHead
{
    param
    (
        [Parameter(Mandatory)]
        [string]$RepositoryUrl
    )

    $remoteHead = @(Invoke-RepositoryGit -Arguments @('ls-remote', '--symref', $RepositoryUrl, 'HEAD'))
    $branchLine = $remoteHead | Where-Object { $_ -match '^ref: refs/heads/.+\s+HEAD$' } | Select-Object -First 1
    if (-not $branchLine -or $branchLine -notmatch '^ref: refs/heads/(.+)\s+HEAD$')
    {
        throw 'The GitHub repository does not advertise a default branch.'
    }

    return $Matches[1]
}

function Select-GitHubRepositoryBranch
{
    param(
        [Parameter(Mandatory)][string]$RepositoryUrl,
        [string]$CurrentBranch,
        [string]$RequestedBranch
    )
    $defaultBranch = Get-GitHubRepositoryHead -RepositoryUrl $RepositoryUrl
    $branches = @(
        Invoke-RepositoryGit -Arguments @('ls-remote', '--heads', $RepositoryUrl) |
            ForEach-Object {
                if ($_ -match '^[0-9a-f]+\s+refs/heads/(.+)$') { $Matches[1] }
            } | Sort-Object -CaseSensitive
    )
    if ($branches.Count -eq 0)
    {
        throw 'The configured GitHub repository does not advertise any branches.'
    }
    if ($branches -cnotcontains $defaultBranch)
    {
        throw 'The GitHub default branch is no longer available. Retry branch discovery.'
    }
    $suggestedBranch = if ($CurrentBranch -and $branches -ccontains $CurrentBranch) { $CurrentBranch } else { $defaultBranch }
    Write-Host "Available GitHub branches: $RepositoryUrl" -ForegroundColor Cyan
    for ($index = 0; $index -lt $branches.Count; $index++)
    {
        $labels = @(
            if ($branches[$index] -ceq $defaultBranch) { 'GitHub default' }
            if ($branches[$index] -ceq $CurrentBranch) { 'current checkout' }
        )
        $suffix = if ($labels.Count -gt 0) { " ($($labels -join ', '))" } else { '' }
        Write-Host "[$($index + 1)] $($branches[$index])$suffix" -ForegroundColor Cyan
    }
    if ($RequestedBranch)
    {
        if ($branches -cnotcontains $RequestedBranch)
        {
            throw "Requested GitHub branch '$RequestedBranch' is not available."
        }
        Write-Host "Selected pipeline branch: $RequestedBranch" -ForegroundColor Cyan
        return $RequestedBranch
    }
    $answer = Read-M365DscValidatedInput -Prompt "Select pipeline branch by number or exact name (Enter: '$suggestedBranch')" `
        -Rules "Choose a number from 1 to $($branches.Count), or an exact case-sensitive branch name. Enter selects '$suggestedBranch'; use its number for a branch named q/quit/exit." `
        -DefaultValue $suggestedBranch -Validate {
            param($Value)
            if ($branches -ccontains $Value) { return }
            $number = 0
            if (-not [int]::TryParse($Value, [ref]$number) -or $number -lt 1 -or $number -gt $branches.Count)
            {
                "Choose a number from 1 to $($branches.Count) or an exact branch name from the list."
            }
        }
    $selectedBranch = if ($branches -ccontains $answer) { $answer } else { $branches[[int]$answer - 1] }
    Write-Host "Selected pipeline branch: $selectedBranch" -ForegroundColor Cyan
    return $selectedBranch
}

function Sync-GitHubRepository
{
    param
    (
        [Parameter(Mandatory)]
        [string]$RepositoryPath,

        [Parameter(Mandatory)]
        [string]$RepositoryUrl,

        [Parameter(Mandatory)]
        [string]$Branch,

        [switch]$LocalOnly,

        [switch]$ConfigurationOnly
    )

    $gitPrefix = @('-C', $RepositoryPath)
    $localBranch = Invoke-RepositoryGit -Arguments ($gitPrefix + @('symbolic-ref', '--short', 'HEAD'))
    $configurationPaths = @(Get-M365DscWorkloadConfigurationPaths -Contract (Get-M365DscWorkloadContract -RepositoryRoot $RepositoryPath))
    Invoke-RepositoryGit -Arguments ($gitPrefix + @('fetch', '--no-tags', $RepositoryUrl, "+refs/heads/${Branch}:refs/bootstrap/github-selected")) | Out-Null
    $incomingContract = Get-M365DscWorkloadContract -RepositoryRoot $RepositoryPath -Revision 'refs/bootstrap/github-selected'
    $configurationPaths = @($configurationPaths + @(Get-M365DscWorkloadConfigurationPaths -Contract $incomingContract) | Select-Object -Unique)
    $stagedPaths = @(Invoke-RepositoryGit -Arguments ($gitPrefix + @('diff', '--cached', '--name-only')))
    $changedPaths = @(Invoke-RepositoryGit -Arguments ($gitPrefix + @('diff', '--name-only', 'HEAD')))
    if ($ConfigurationOnly)
    {
        $untracked = @(Invoke-RepositoryGit -Arguments ($gitPrefix + @('ls-files', '--others', '--exclude-standard')))
        if (@($untracked | Where-Object { $_ -notin $configurationPaths }).Count)
        {
            throw 'Configuration-only publication permits untracked files only at the workload configuration paths. Preserve other files separately before retrying.'
        }
    }
    if ($stagedPaths.Count -gt 0 -or @($changedPaths | Where-Object { $_ -notin $configurationPaths }).Count -gt 0)
    {
        throw 'Local checkout has staged changes or edits outside ProjectSettings.yml and Azure.yml. Commit or stash them before synchronizing.'
    }

    $sourceCommit = Invoke-RepositoryGit -Arguments ($gitPrefix + @('rev-parse', 'refs/bootstrap/github-selected'))
    $configurationBackups = @{}
    try
    {
        $trackedConfigurationPaths = @(Invoke-RepositoryGit -Arguments ($gitPrefix + @('ls-files', '--') + $configurationPaths))
        foreach ($relativePath in $configurationPaths)
        {
            $path = Join-Path -Path $RepositoryPath -ChildPath ($relativePath -replace '/', '\')
            if (Test-Path -LiteralPath $path -PathType Leaf)
            {
                $configurationBackups[$path] = [IO.File]::ReadAllBytes($path)
            }
        }
        foreach ($relativePath in $configurationPaths)
        {
            $path = Join-Path -Path $RepositoryPath -ChildPath ($relativePath -replace '/', '\')
            if ($relativePath -notin $trackedConfigurationPaths -and $configurationBackups.ContainsKey($path))
            {
                Remove-Item -LiteralPath $path -ErrorAction Stop
            }
        }
        if ($trackedConfigurationPaths.Count -gt 0)
        {
            Invoke-RepositoryGit -Arguments ($gitPrefix + @('restore', '--worktree', '--') + $trackedConfigurationPaths) | Out-Null
        }
        if ($localBranch -cne $Branch)
        {
            $remoteBranch = @(Invoke-RepositoryGit -Arguments ($gitPrefix + @('ls-remote', '--heads', 'origin', "refs/heads/$Branch")))
            if ($remoteBranch.Count -gt 0)
            {
                Invoke-RepositoryGit -Arguments ($gitPrefix + @('fetch', '--no-tags', 'origin', "+refs/heads/${Branch}:refs/remotes/origin/$Branch")) | Out-Null
            }
            & $script:GitCommand.Source -C $RepositoryPath show-ref --verify --quiet "refs/heads/$Branch"
            $localBranchExists = $LASTEXITCODE -eq 0
            if ($LASTEXITCODE -notin @(0, 1)) { throw "Could not inspect local branch '$Branch'." }
            if ($localBranchExists)
            {
                Invoke-RepositoryGit -Arguments ($gitPrefix + @('switch', '--', $Branch)) | Out-Null
            }
            elseif ($remoteBranch.Count -gt 0)
            {
                Invoke-RepositoryGit -Arguments ($gitPrefix + @('switch', '--create', $Branch, '--track', "origin/$Branch")) | Out-Null
            }
            else
            {
                Invoke-RepositoryGit -Arguments ($gitPrefix + @('switch', '--create', $Branch, '--no-track', $sourceCommit)) | Out-Null
            }
        }
        $localCommit = Invoke-RepositoryGit -Arguments ($gitPrefix + @('rev-parse', 'HEAD'))
        & $script:GitCommand.Source -C $RepositoryPath merge-base --is-ancestor $sourceCommit $localCommit
        $githubAlreadyIntegrated = $LASTEXITCODE -eq 0
        if ($LASTEXITCODE -notin @(0, 1))
        {
            throw "Could not compare the local checkout with GitHub (Git exit code $LASTEXITCODE)."
        }
        if (-not $githubAlreadyIntegrated)
        {
            try
            {
                $mergeMode = if ($LocalOnly) { '--ff-only' } else { '--ff' }
                Invoke-RepositoryGit -Arguments ($gitPrefix + @('merge', $mergeMode, '--no-edit', $sourceCommit)) | Out-Null
            }
            catch
            {
                $mergeError = $_
                & $script:GitCommand.Source -C $RepositoryPath rev-parse --verify --quiet MERGE_HEAD | Out-Null
                if ($LASTEXITCODE -eq 0)
                {
                    Invoke-RepositoryGit -Arguments ($gitPrefix + @('merge', '--abort')) | Out-Null
                    throw "GitHub updates conflict with local commits in '$RepositoryPath'. The merge was aborted and Azure DevOps was not changed. Resolve the conflicts manually and rerun bootstrap. $($mergeError.Exception.Message)"
                }
                throw $mergeError
            }
        }
    }
    finally
    {
        foreach ($path in $configurationBackups.Keys)
        {
            $null = [IO.Directory]::CreateDirectory((Split-Path -Path $path -Parent))
            [IO.File]::WriteAllBytes($path, $configurationBackups[$path])
        }
    }

    $updatedCommit = Invoke-RepositoryGit -Arguments ($gitPrefix + @('rev-parse', 'HEAD'))
    if ($ConfigurationOnly) { Assert-M365DscWorkloadCodeUnmodified -RepositoryRoot $RepositoryPath }
    if ($LocalOnly)
    {
        Invoke-RepositoryGit -Arguments ($gitPrefix + @('fetch', '--no-tags', 'origin', "+refs/heads/${Branch}:refs/remotes/origin/$Branch")) | Out-Null
        Invoke-RepositoryGit -Arguments ($gitPrefix + @('branch', "--set-upstream-to=origin/$Branch", $Branch)) | Out-Null
        Write-Host "GitHub source checkout is synchronized on '$Branch' at '$updatedCommit'. No commits were created or pushed." -ForegroundColor Green
        return
    }
    Invoke-RepositoryGit -Arguments ($gitPrefix + @('push', '--no-force', '--no-mirror', '--no-follow-tags', 'origin', "${updatedCommit}:refs/heads/$Branch")) | Out-Null
    Invoke-RepositoryGit -Arguments ($gitPrefix + @('fetch', '--no-tags', 'origin', "+refs/heads/${Branch}:refs/remotes/origin/$Branch")) | Out-Null
    Invoke-RepositoryGit -Arguments ($gitPrefix + @('branch', "--set-upstream-to=origin/$Branch", $Branch)) | Out-Null
    $remoteCommit = @(Invoke-RepositoryGit -Arguments ($gitPrefix + @('ls-remote', 'origin', "refs/heads/$Branch")))
    if ($remoteCommit.Count -ne 1 -or ($remoteCommit[0] -split '\s+')[0] -ne $updatedCommit)
    {
        throw 'Azure DevOps and the local checkout did not converge to the same commit. Retry synchronization.'
    }

    Write-Host "Synchronized GitHub branch '$Branch' at '$sourceCommit' into Azure DevOps and the local checkout at '$updatedCommit', preserving local commits." -ForegroundColor Green
}

function Assert-GitHubSourceCheckoutPath
{
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$PipelineRepositoryPath,
        [Parameter(Mandatory)][string]$RepositoryUrl
    )
    $resolvedPath = [IO.Path]::GetFullPath($Path, $SourceRoot).TrimEnd('\')
    foreach ($otherPath in $SourceRoot, $PipelineRepositoryPath)
    {
        $otherRoot = [IO.Path]::GetFullPath($otherPath).TrimEnd('\')
        if ($resolvedPath.Equals($otherRoot, [StringComparison]::OrdinalIgnoreCase) -or
            $resolvedPath.StartsWith("$otherRoot\", [StringComparison]::OrdinalIgnoreCase) -or
            $otherRoot.StartsWith("$resolvedPath\", [StringComparison]::OrdinalIgnoreCase))
        {
            throw 'GithubLocalPath must be separate from, and not contain, the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) or the Azure DevOps checkout at LocalPath.'
        }
    }
    $ancestor = $resolvedPath
    while ($ancestor)
    {
        if ((Test-Path -LiteralPath $ancestor) -and
            ((Get-Item -LiteralPath $ancestor -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint))
        {
            throw 'GithubLocalPath cannot traverse symbolic links or junctions.'
        }
        $ancestor = Split-Path -Path $ancestor -Parent
    }
    if (Test-Path -LiteralPath $resolvedPath)
    {
        if (-not (Test-Path -LiteralPath $resolvedPath -PathType Container))
        {
            throw 'GithubLocalPath must identify a directory.'
        }
        if (@(Get-ChildItem -LiteralPath $resolvedPath -Force -ErrorAction Stop).Count)
        {
            if (-not (Test-GitRemoteMatches -RepositoryPath $resolvedPath -ExpectedRemote $RepositoryUrl))
            {
                throw 'GithubLocalPath is not empty or a clone of the configured GitHub repository.'
            }
            $gitRoot = Invoke-RepositoryGit -Arguments @('-C', $resolvedPath, 'rev-parse', '--show-toplevel')
            if (-not [IO.Path]::GetFullPath([string]$gitRoot).TrimEnd('\').Equals($resolvedPath, [StringComparison]::OrdinalIgnoreCase))
            {
                throw 'GithubLocalPath must identify the root of the GitHub checkout.'
            }
        }
    }
    return $resolvedPath
}

function Sync-GitHubSourceCheckout
{
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$PipelineRepositoryPath,
        [Parameter(Mandatory)][string]$RepositoryUrl,
        [Parameter(Mandatory)][string]$Branch
    )
    $checkoutPath = Assert-GitHubSourceCheckoutPath -Path $Path -SourceRoot $SourceRoot `
        -PipelineRepositoryPath $PipelineRepositoryPath -RepositoryUrl $RepositoryUrl
    if (-not (Test-Path -LiteralPath $checkoutPath))
    {
        New-Item -ItemType Directory -Path $checkoutPath -Force -ErrorAction Stop | Out-Null
    }
    if (-not @(Get-ChildItem -LiteralPath $checkoutPath -Force -ErrorAction Stop).Count)
    {
        Invoke-RepositoryGit -Arguments @('clone', '--branch', $Branch, '--', $RepositoryUrl, $checkoutPath) | Out-Null
    }
    $customizeWorkload = Test-M365DscWorkloadCustomization -SourceRoot $SourceRoot
    Sync-GitHubRepository -RepositoryPath $checkoutPath -RepositoryUrl $RepositoryUrl -Branch $Branch -LocalOnly -ConfigurationOnly:(-not $customizeWorkload)
    Sync-M365DscPipelinePublicConfiguration -SourceRoot $SourceRoot -TargetRoot $checkoutPath -IncludeMetadata
    Write-Host "Public configuration synchronized into GitHub source checkout '$checkoutPath'. No live secrets, commits or pushes were written to GitHub." -ForegroundColor Green
}

$sourceSettingsPath = Join-Path -Path $repositoryRoot -ChildPath 'source\Global\ProjectSettings.yml'
$sourceAzurePath = Join-Path -Path $repositoryRoot -ChildPath 'source\Global\Azure.yml'
if (-not (Test-Path -LiteralPath $sourceSettingsPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $sourceAzurePath -PathType Leaf))
{
    throw 'Both source/Global/ProjectSettings.yml and source/Global/Azure.yml are required.'
}

$datum = New-DatumStructure -DefinitionFile (Join-Path -Path $repositoryRoot -ChildPath 'source\Datum.yml')
$datum = Get-M365DscProjectSecrets -Datum $datum -CredentialType personal-access-token
$projectSettings = $datum.Global.ProjectSettings
$customizeWorkload = Test-M365DscWorkloadCustomization -SourceRoot $repositoryRoot
$script:OrganizationName = [string](Get-RequiredConfigurationValue -Configuration $projectSettings -Name 'OrganizationName' -Path 'source/Global/ProjectSettings.yml: OrganizationName')
$script:ProjectName = [string](Get-RequiredConfigurationValue -Configuration $projectSettings -Name 'ProjectName' -Path 'source/Global/ProjectSettings.yml: ProjectName')
$script:RepositoryName = [string](Get-RequiredConfigurationValue -Configuration $projectSettings -Name 'RepositoryName' -Path 'source/Global/ProjectSettings.yml: RepositoryName')
$script:GitHubRepositoryUrl = [string](Get-RequiredConfigurationValue -Configuration $projectSettings -Name 'GitHubRepositoryUrl' -Path 'source/Global/ProjectSettings.yml: GitHubRepositoryUrl')
$localPathValue = [string](Get-RequiredConfigurationValue -Configuration $projectSettings -Name 'LocalPath' -Path 'source/Global/ProjectSettings.yml: LocalPath')
$githubLocalPath = [string]$projectSettings.GithubLocalPath
$gitUserName = [string](Get-RequiredConfigurationValue -Configuration $projectSettings -Name 'GitUserName' -Path 'source/Global/ProjectSettings.yml: GitUserName')
$gitUserEmail = [string](Get-RequiredConfigurationValue -Configuration $projectSettings -Name 'GitUserEmail' -Path 'source/Global/ProjectSettings.yml: GitUserEmail')
$plainPat = [string]$projectSettings.PersonalAccessToken

if ($script:OrganizationName -notmatch '^[A-Za-z0-9._-]+$')
{
    throw "Invalid OrganizationName in 'source/Global/ProjectSettings.yml'."
}
if ($script:ProjectName -notmatch '^[A-Za-z0-9._ -]+$' -or
    $script:RepositoryName -notmatch '^[A-Za-z0-9._ -]+$')
{
    throw 'ProjectName and RepositoryName in ProjectSettings.yml may contain only letters, digits, spaces, periods, underscores, and hyphens.'
}

$githubUri = $null
if (-not [Uri]::TryCreate($script:GitHubRepositoryUrl, [UriKind]::Absolute, [ref]$githubUri) -or
    $githubUri.Scheme -ne 'https' -or $githubUri.Host -ne 'github.com')
{
    throw 'GitHubRepositoryUrl in ProjectSettings.yml must be an HTTPS URL hosted on github.com.'
}

$resolvedLocalPath = [IO.Path]::GetFullPath($localPathValue)
$repositoryPrefix = $repositoryRoot.TrimEnd('\') + '\'
if ($resolvedLocalPath.Equals($repositoryRoot, [StringComparison]::OrdinalIgnoreCase) -or
    $resolvedLocalPath.StartsWith($repositoryPrefix, [StringComparison]::OrdinalIgnoreCase))
{
    throw 'LocalPath must place the workload checkout outside the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper).'
}
if (-not [string]::IsNullOrWhiteSpace($githubLocalPath))
{
    $githubLocalPath = Assert-GitHubSourceCheckoutPath -Path $githubLocalPath -SourceRoot $repositoryRoot `
        -PipelineRepositoryPath $resolvedLocalPath -RepositoryUrl $script:GitHubRepositoryUrl
}

$encodedProjectName = [Uri]::EscapeDataString($script:ProjectName)
$encodedRepositoryName = [Uri]::EscapeDataString($script:RepositoryName)
$cloneUrl = "https://$script:OrganizationName@dev.azure.com/$script:OrganizationName/$encodedProjectName/_git/$encodedRepositoryName"

if (Test-Path -LiteralPath $resolvedLocalPath)
{
    if (-not (Test-Path -LiteralPath $resolvedLocalPath -PathType Container))
    {
        throw "LocalPath '$resolvedLocalPath' exists and is not a directory."
    }

    if (@(Get-ChildItem -LiteralPath $resolvedLocalPath -Force).Count -gt 0 -and
        -not (Test-GitRemoteMatches -RepositoryPath $resolvedLocalPath -ExpectedRemote $cloneUrl))
    {
        throw "LocalPath '$resolvedLocalPath' is not empty or a clone of the configured Azure DevOps repository."
    }
}

$script:AuthorizationHeader = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$plainPat"))
$script:GitAuthorizationHeader = "AUTHORIZATION: $($script:AuthorizationHeader)"
$plainPat = $null
$datum = $null
$projectSettings = $null

try
{
    $currentBranch = $null
    if (Test-Path -LiteralPath $resolvedLocalPath -PathType Container)
    {
        if (@(Get-ChildItem -LiteralPath $resolvedLocalPath -Force).Count -gt 0)
        {
            $currentBranch = Invoke-RepositoryGit -Arguments @('-C', $resolvedLocalPath, 'symbolic-ref', '--short', 'HEAD')
        }
    }
    $githubBranch = Select-GitHubRepositoryBranch -RepositoryUrl $script:GitHubRepositoryUrl `
        -CurrentBranch $currentBranch -RequestedBranch $Branch
    do
    {
        Write-Host "Ensuring Azure DevOps project '$script:ProjectName' exists."
        Ensure-AzureDevOpsProject
        Write-Host "Importing '$script:GitHubRepositoryUrl' into Azure DevOps repository '$script:RepositoryName'."
        $repositoryReady = Ensure-AzureDevOpsRepository
    } until ($repositoryReady)
    $encodedProjectName = [Uri]::EscapeDataString($script:ProjectName)
    $cloneUrl = "https://$script:OrganizationName@dev.azure.com/$script:OrganizationName/$encodedProjectName/_git/$encodedRepositoryName"
    $script:AuthorizationHeader = $null

    if (-not (Test-Path -LiteralPath $resolvedLocalPath))
    {
        $null = New-Item -ItemType Directory -Path $resolvedLocalPath -Force
    }

    $newClone = @(Get-ChildItem -LiteralPath $resolvedLocalPath -Force).Count -eq 0
    if ($newClone)
    {
        Set-GitAuthorizationHeader -AuthorizationHeader $script:GitAuthorizationHeader
        try
        {
            & $script:GitCommand.Source clone $cloneUrl $resolvedLocalPath
            if ($LASTEXITCODE -ne 0)
            {
                throw "Failed to clone '$script:RepositoryName' from Azure DevOps."
            }
        }
        finally
        {
            Restore-GitAuthorizationHeader
        }

    }

    & $script:GitCommand.Source -C $resolvedLocalPath config user.name $gitUserName
    if ($LASTEXITCODE -ne 0)
    {
        throw 'Failed to configure GitUserName in the local repository.'
    }
    & $script:GitCommand.Source -C $resolvedLocalPath config user.email $gitUserEmail
    if ($LASTEXITCODE -ne 0)
    {
        throw 'Failed to configure GitUserEmail in the local repository.'
    }

    Set-GitAuthorizationHeader -AuthorizationHeader $script:GitAuthorizationHeader
    try
    {
        Sync-GitHubRepository -RepositoryPath $resolvedLocalPath -RepositoryUrl $script:GitHubRepositoryUrl -Branch $githubBranch -ConfigurationOnly:(-not $customizeWorkload)
        Copy-WorkshopConfiguration -SourceRoot $repositoryRoot -TargetRoot $resolvedLocalPath
        Publish-M365DscPipelinePublicConfiguration -RepositoryRoot $resolvedLocalPath -Branch $githubBranch
    }
    finally
    {
        Restore-GitAuthorizationHeader
    }

    if (-not [string]::IsNullOrWhiteSpace($githubLocalPath))
    {
        Sync-GitHubSourceCheckout -Path $githubLocalPath -SourceRoot $repositoryRoot `
            -PipelineRepositoryPath $resolvedLocalPath -RepositoryUrl $script:GitHubRepositoryUrl -Branch $githubBranch
    }

    Write-Host "Azure DevOps repository '$script:RepositoryName' is ready at '$resolvedLocalPath'." -ForegroundColor Green
}
finally
{
    Restore-GitAuthorizationHeader
    $script:AuthorizationHeader = $null
    $script:GitAuthorizationHeader = $null
    $plainPat = $null
    $protectionPassword = $null
    $secureProtectionPassword = $null
    $datum = $null
    $projectSettings = $null
}
