[CmdletBinding()]
param(
    [string]$PipelineRepositoryPath,
    [string]$PipelineBranch
)

. "$PSScriptRoot\PipelineCredentials.ps1"
. "$PSScriptRoot\PipelineConfiguration.ps1"

function Resolve-AzureDevOpsPipelineRepository
{
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][uri]$ExpectedRemote
    )
    $resolvedPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path.TrimEnd('\')
    $sourcePath = (Resolve-Path -LiteralPath $SourceRoot -ErrorAction Stop).Path.TrimEnd('\')
    if ($resolvedPath.Equals($sourcePath, [StringComparison]::OrdinalIgnoreCase) -or
        $resolvedPath.StartsWith("$sourcePath\", [StringComparison]::OrdinalIgnoreCase) -or
        $sourcePath.StartsWith("$resolvedPath\", [StringComparison]::OrdinalIgnoreCase))
    {
        throw 'The workload checkout must be outside the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper). No [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper) files will be committed or pushed.'
    }
    $gitRoot = git -C $resolvedPath rev-parse --show-toplevel
    if ($LASTEXITCODE -ne 0 -or [IO.Path]::GetFullPath([string]$gitRoot).TrimEnd('\') -ne $resolvedPath)
    {
        throw "PipelineRepositoryPath '$resolvedPath' must be the root of a Git checkout."
    }
    $remote = git -C $resolvedPath remote get-url origin
    $remoteUri = $null
    if ($LASTEXITCODE -ne 0 -or
        -not [Uri]::TryCreate([string]$remote, [UriKind]::Absolute, [ref]$remoteUri) -or
        $remoteUri.Scheme -ne $ExpectedRemote.Scheme -or
        $remoteUri.Host -ne $ExpectedRemote.Host -or
        [Uri]::UnescapeDataString($remoteUri.AbsolutePath).TrimEnd('/') -ne
        [Uri]::UnescapeDataString($ExpectedRemote.AbsolutePath).TrimEnd('/'))
    {
        throw "Workload checkout '$resolvedPath' is not a clone of the configured Azure DevOps workload repository."
    }
    $stagedPaths = @(git -C $resolvedPath diff --cached --name-only)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect staged workload checkout changes.' }
    $changedPaths = @(git -C $resolvedPath diff --name-only HEAD)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect workload checkout changes.' }
    $configurationPaths = @(Get-M365DscWorkloadConfigurationPaths -Contract (Get-M365DscWorkloadContract -RepositoryRoot $resolvedPath))
    if ($stagedPaths.Count -gt 0 -or @($changedPaths | Where-Object { $_ -notin $configurationPaths }).Count -gt 0)
    {
        throw 'The workload checkout has staged changes or edits outside local configuration. Commit or stash them before configuring pipelines.'
    }
    return $resolvedPath
}

function Set-AzureDevOpsPipelineDefaultBranch
{
    param(
        [Parameter(Mandatory)][ValidateRange(1, [int]::MaxValue)][int]$PipelineId,
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$RepositoryId,
        [Parameter(Mandatory)][string]$YamlPath,
        [Parameter(Mandatory)][string]$Branch,
        [string]$PreviousYamlPath
    )
    $definition = Invoke-VSTeamRequest -Area build -Resource definitions -Id $PipelineId `
        -ProjectName $ProjectName -Version 7.1 -Method Get
    if ($definition.repository.id -ne $RepositoryId -or $definition.process.type -ne 2 -or
        ($definition.process.yamlFilename -replace '\\', '/').TrimStart('/') -notin @($YamlPath, $PreviousYamlPath) -or
        -not $definition.revision)
    {
        throw "Pipeline '$PipelineId' does not have the expected repository, YAML path, or definition revision. Its branch was not changed."
    }
    $branchRef = "refs/heads/$Branch"
    if ($definition.repository.defaultBranch -ceq $branchRef -and $definition.process.yamlFilename -ceq $YamlPath) { return }
    $definition.repository.defaultBranch = $branchRef
    $definition.process.yamlFilename = $YamlPath
    $updated = Invoke-VSTeamRequest -Area build -Resource definitions -Id $PipelineId `
        -ProjectName $ProjectName -Version 7.1 -Method Put `
        -QueryString @{ secretsSourceDefinitionId = $PipelineId; secretsSourceDefinitionRevision = $definition.revision } `
        -Body ($definition | ConvertTo-Json -Depth 100 -Compress)
    if ($updated.repository.defaultBranch -cne $branchRef -or $updated.process.yamlFilename -cne $YamlPath -or
        $updated.repository.id -ne $RepositoryId)
    {
        throw "Azure DevOps did not confirm default branch '$branchRef' for pipeline '$PipelineId'."
    }
    Write-Host "Pipeline '$PipelineId' default branch is now '$branchRef'."
}

function New-AzureDevOpsBranchPipeline
{
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ProjectName,
        [Parameter(Mandatory)][string]$RepositoryId,
        [Parameter(Mandatory)][string]$RepositoryName,
        [Parameter(Mandatory)][string]$YamlPath,
        [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][ValidateRange(1, [int]::MaxValue)][int]$QueueId
    )
    $branchRef = "refs/heads/$Branch"
    $body = @{
        name = $Name
        type = 'build'
        queue = @{ id = $QueueId }
        repository = @{
            id = $RepositoryId
            name = $RepositoryName
            type = 'TfsGit'
            defaultBranch = $branchRef
        }
        process = @{ type = 2; yamlFilename = $YamlPath }
    } | ConvertTo-Json -Depth 10 -Compress
    $created = Invoke-VSTeamRequest -Area build -Resource definitions -ProjectName $ProjectName `
        -Version 7.1 -Method Post -Body $body
    if (-not $created.id -or $created.repository.id -ne $RepositoryId -or
        $created.repository.defaultBranch -cne $branchRef -or $created.process.yamlFilename -ne $YamlPath)
    {
        throw "Azure DevOps did not confirm pipeline '$Name' on selected branch '$branchRef'."
    }
}

$defaultModulePaths = @(
    if ($PSVersionTable.PSEdition -eq 'Core')
    {
        Join-Path -Path ([Environment]::GetFolderPath('MyDocuments')) -ChildPath 'PowerShell\Modules'
        Join-Path -Path $env:ProgramFiles -ChildPath 'PowerShell\Modules'
    }
    else
    {
        Join-Path -Path ([Environment]::GetFolderPath('MyDocuments')) -ChildPath 'WindowsPowerShell\Modules'
    }
    Join-Path -Path $PSHOME -ChildPath 'Modules'
    Join-Path -Path $env:ProgramFiles -ChildPath 'WindowsPowerShell\Modules'
    Join-Path -Path $env:windir -ChildPath 'System32\WindowsPowerShell\v1.0\Modules'
)
$currentModulePaths = $env:PSModulePath -split [System.IO.Path]::PathSeparator | Where-Object { $_ }
$env:PSModulePath = (@($defaultModulePaths) + $currentModulePaths | Select-Object -Unique) -join [System.IO.Path]::PathSeparator

$requiredModulesPath = (Resolve-Path -Path $PSScriptRoot\..\..\output\RequiredModules).Path
if ($env:PSModulePath -notlike "*$requiredModulesPath*")
{
    $env:PSModulePath = $env:PSModulePath + ";$requiredModulesPath"
}

Import-Module -Name VSTeam -RequiredVersion '7.15.2' -ErrorAction Stop
Import-Module -Name $PSScriptRoot\AzHelpers.psm1 -Force -ErrorAction Stop

$datum = New-DatumStructure -DefinitionFile $PSScriptRoot\..\..\source\Datum.yml
$datum = Get-M365DscProjectConfiguration -Datum $datum
$sourceRepositoryRoot = (Resolve-Path -LiteralPath "$PSScriptRoot\..\..").Path
if (-not $PipelineRepositoryPath)
{
    $PipelineRepositoryPath = [string]$datum.Global.ProjectSettings.LocalPath
}
if ([string]::IsNullOrWhiteSpace($PipelineRepositoryPath))
{
    throw 'Set LocalPath in development ProjectSettings.yml or supply -PipelineRepositoryPath.'
}
$settings = $datum.Global.ProjectSettings
$customizeWorkload = Test-M365DscWorkloadCustomization -SourceRoot $sourceRepositoryRoot
$expectedRemote = "https://dev.azure.com/$($settings.OrganizationName)/$([Uri]::EscapeDataString($settings.ProjectName))/_git/$([Uri]::EscapeDataString($settings.RepositoryName))"
$PipelineRepositoryPath = Resolve-AzureDevOpsPipelineRepository -Path $PipelineRepositoryPath `
    -SourceRoot $sourceRepositoryRoot -ExpectedRemote $expectedRemote
$workloadContract = Get-M365DscWorkloadContract -RepositoryRoot $PipelineRepositoryPath
$delivery = 'AzureDevOps'
if ($delivery -notin $workloadContract.CredentialDelivery)
{
    throw "Workload contract does not support credential delivery '$delivery'."
}
$checkoutBranch = git -C $PipelineRepositoryPath symbolic-ref --short HEAD
if ($LASTEXITCODE -ne 0) { throw 'The workload checkout must be on a named branch.' }
if ($PipelineBranch -and $checkoutBranch -cne $PipelineBranch)
{
    throw "The workload checkout is on '$checkoutBranch', not selected branch '$PipelineBranch'."
}
$PipelineBranch = [string]$checkoutBranch
if (-not $customizeWorkload)
{
    Assert-M365DscWorkloadCodeUnmodified -RepositoryRoot $PipelineRepositoryPath
    Write-Host 'Configuration-only publication: YAML values are filled; workload code, workflows and native credential delivery remain upstream-owned.' -ForegroundColor Cyan
}
elseif ($workloadContract.IsLegacy)
{
    $artifactIssues = @(Get-M365DscPipelineCredentialAssetIssues -SourceRoot $sourceRepositoryRoot)
    if ($artifactIssues.Count) { throw ($artifactIssues -join ' ') }
}

# ----------------------------------------------------------
#            Setting project parameters
# ----------------------------------------------------------
if ($datum.Global.ProjectSettings.OrganizationName -eq '<OrganizationName>' -or $null -eq $datum.Global.ProjectSettings.OrganizationName)
{
    $datum.Global.ProjectSettings.OrganizationName = Read-M365DscValidatedInput -Prompt 'Enter the name of your Azure DevOps organization' `
        -Rules 'Enter the organization name, not a URL; letters, digits, periods, underscores, and hyphens only.' `
        -Validate { param($Value) if ($Value -notmatch '^[A-Za-z0-9._-]+$') { 'Enter an organization name using letters, digits, periods, underscores, and hyphens.' } }
    $datum.Global.ProjectSettings | ConvertTo-Yaml | Out-File $PSScriptRoot\..\..\source\Global\ProjectSettings.yml
}

if ($datum.Global.ProjectSettings.ProjectName -eq '<ProjectName>' -or $null -eq $datum.Global.ProjectSettings.ProjectName)
{
    $guessedProjectName = $PSScriptRoot.Split('\')[-3]
    $choice = Read-M365DscValidatedInput -Prompt "Enter the name of your Azure DevOps project or press <Enter> to use the default ($guessedProjectName)" `
        -Rules "Enter a non-empty project name; Enter uses '$guessedProjectName'." -DefaultValue $guessedProjectName
    $datum.Global.ProjectSettings.ProjectName = $choice
    $datum.Global.ProjectSettings | ConvertTo-Yaml | Out-File $PSScriptRoot\..\..\source\Global\ProjectSettings.yml
}

if ($datum.Global.ProjectSettings.AgentPoolName -eq '<AgentPoolName>' -or $null -eq $datum.Global.ProjectSettings.AgentPoolName)
{
    $proposedAgentPoolName = "$($datum.Global.ProjectSettings.ProjectName)DSC"
    $choice = Read-M365DscValidatedInput -Prompt "Enter the name of your Azure DevOps agent pool or press <Enter> to use the default ($proposedAgentPoolName)" `
        -Rules "Enter a non-empty agent pool name; Enter uses '$proposedAgentPoolName'." -DefaultValue $proposedAgentPoolName
    $datum.Global.ProjectSettings.AgentPoolName = $choice
    $datum.Global.ProjectSettings | ConvertTo-Yaml | Out-File $PSScriptRoot\..\..\source\Global\ProjectSettings.yml
}

$settingsGitPath = "$($workloadContract.Prefix)source/Global/ProjectSettings.yml"
Sync-M365DscPipelinePublicConfiguration -SourceRoot $sourceRepositoryRoot -TargetRoot $PipelineRepositoryPath -IncludeMetadata
$settingsChanges = @(git -C $PipelineRepositoryPath diff --name-only -- $settingsGitPath)
if ($LASTEXITCODE -ne 0) { throw 'Failed to inspect pipeline ProjectSettings.yml changes.' }

$datum = Get-M365DscProjectSecrets -Datum $datum -CredentialType personal-access-token
Set-VSTeamAccount -Account "https://dev.azure.com/$($datum.Global.ProjectSettings.OrganizationName)/" -PersonalAccessToken $datum.Global.ProjectSettings.PersonalAccessToken -ErrorAction Stop
Write-Host "Connected to Azure DevOps organization '$($datum.Global.ProjectSettings.OrganizationName)' with PAT."

# ----------------------------------------------------------
#            Creating project and agent pool
# ----------------------------------------------------------
try
{
    Get-VSTeamPool | Out-Null
}
catch
{
    Write-Error "No data returned from Azure DevOps organization '$($datum.Global.ProjectSettings.OrganizationName)'. The authentication might have failed, please check the Organization Name and the PAT."
    return
}

try
{
    Get-VSTeamProject -Name $datum.Global.ProjectSettings.ProjectName -WarningAction SilentlyContinue | Out-Null
    Write-Host "Project '$($datum.Global.ProjectSettings.ProjectName)' already exists."
}
catch
{
    $project = Add-VSTeamProject -ProjectName $datum.Global.ProjectSettings.ProjectName -Description 'Microsoft365DSCWorkshop Demo Project' -Visibility public -ProcessTemplate Agile
    if ($null -eq $project)
    {
        Write-Error "Failed to create project '$($datum.Global.ProjectSettings.ProjectName)'. Please check the warnings above."
        return
    }
    else
    {
        Write-Host "Project '$($datum.Global.ProjectSettings.ProjectName)' created."
    }
}

$uri = "https://dev.azure.com/$($datum.Global.ProjectSettings.OrganizationName)/$($datum.Global.ProjectSettings.ProjectName)/_apis/distributedtask/queues/?api-version=5.1"
$queues = Invoke-VSTeamRequest -Url $uri

if (-not ($queues.value.name -eq $datum.Global.ProjectSettings.AgentPoolName))
{
    $requestBodyAgentPool = @{
        name          = $datum.Global.ProjectSettings.AgentPoolName
        autoProvision = $true
        autoUpdate    = $true
        autoSize      = $true
        isHosted      = $false
        poolType      = 'automation'
    } | ConvertTo-Json

    $queue = Invoke-VSTeamRequest -Url $uri -Method POST -ContentType 'application/json' -Body $requestBodyAgentPool
    Write-Host "Agent pool '$($datum.Global.ProjectSettings.AgentPoolName)' created."

    $url = "https://dev.azure.com/$($datum.Global.ProjectSettings.OrganizationName)/$($datum.Global.ProjectSettings.ProjectName)/_apis/pipelines/pipelinePermissions/queue/$($queue.id)?api-version=7.1-preview.1"
    $body = @{
        allPipelines = @{
            authorized = 'true'
        }
    } | ConvertTo-Json

    Write-Host "Allowing all pipelines to use agent pool '$($datum.Global.ProjectSettings.AgentPoolName)' in project '$($datum.Global.ProjectSettings.ProjectName)'."
    $response = Invoke-VSTeamRequest -Url $url -Body $body -ContentType application/json -Method PATCH
}
else
{
    $queue = $queues.value | Where-Object name -EQ $datum.Global.ProjectSettings.AgentPoolName | Select-Object -First 1
    Write-Host "Agent pool '$($datum.Global.ProjectSettings.AgentPoolName)' already exists."
}

Write-Host ''
Write-Host "Disabling features in project '$($datum.Global.ProjectSettings.ProjectName)'."
$project = Get-VSTeamProject -Name $datum.Global.ProjectSettings.ProjectName

$featuresToDisable = 'ms.feed.feed', #Artifacts
'ms.vss-work.agile', #Boards
'ms.vss-test-web.test' #Test Plans
#'ms.vss-code.version-control' #Repos

foreach ($featureToDisable in $featuresToDisable)
{
    $id = "host/project/$($project.Id)/$featureToDisable"
    $buildFeature = Invoke-VSTeamRequest -Area FeatureManagement -Resource FeatureStates -Id $id
    $buildFeature.state = 'disabled'
    $buildFeature = $buildFeature | ConvertTo-Json

    Write-Host "Disabling feature '$featureToDisable' in project '$($datum.Global.ProjectSettings.ProjectName)'."
    Invoke-VSTeamRequest -Method Patch -ContentType 'application/json' -Body $buildFeature -Area FeatureManagement -Resource FeatureStates -Id $id -Version '7.1-preview.1' | Out-Null
}

# ----------------------------------------------------------
#            Creating environments in project
# ----------------------------------------------------------
Write-Host ''
Write-Host "Creating environments in project '$($datum.Global.ProjectSettings.ProjectName)'."

$environments = $datum.Global.Azure.Environments.Keys
$existingEnvironments = Invoke-VSTeamRequest -Method Get -Area distributedtask -Resource environments -Version '7.1-preview.1' -ProjectName $datum.Global.ProjectSettings.ProjectName

foreach ($environment in $environments)
{
    Write-M365DscEnvironmentContext -EnvironmentName $environment `
        -TenantName $datum.Global.Azure.Environments[$environment].AzTenantName `
        -Operation 'Configuring the Azure DevOps environment'

    if (-not ($existingEnvironments.value | Where-Object { $_.name -eq $environment }))
    {
        Write-Host "Creating environment '$environment' in project '$($datum.Global.ProjectSettings.ProjectName)'."
        $requestBodyEnvironment = @{
            name = $environment
        } | ConvertTo-Json

        $environment = Invoke-VSTeamRequest -Method Post -ContentType application/json -Body $requestBodyEnvironment -ProjectName $datum.Global.ProjectSettings.ProjectName -Area distributedtask -Resource environments -Version 7.1
        $url = "https://dev.azure.com/$($datum.Global.ProjectSettings.OrganizationName)/$($datum.Global.ProjectSettings.ProjectName)/_apis/pipelines/pipelinePermissions/environment/$($environment.id)?api-version=7.1-preview.1"
        $body = @{
            allPipelines = @{
                authorized = 'true'
            }
        } | ConvertTo-Json

        Write-Host "Allowing all pipelines to use environment '$environment' in project '$($datum.Global.ProjectSettings.ProjectName)'."
        $response = Invoke-VSTeamRequest -Url $url -Body $body -ContentType application/json -Method PATCH
    }
    else
    {
        Write-Host "Environment '$environment' already exists in project '$($datum.Global.ProjectSettings.ProjectName)'."
    }
}

# ------------------------------------------------------------------
#        Configuring environment-driven pipelines and pool defaults
# ------------------------------------------------------------------
Write-Host 'Populating workload configuration without changing its template schema.' -ForegroundColor Cyan
Write-Host "[Progress] Upcoming Git publication: Azure DevOps organization '$($datum.Global.ProjectSettings.OrganizationName)', project '$($datum.Global.ProjectSettings.ProjectName)', repository '$($datum.Global.ProjectSettings.RepositoryName)', branch '$PipelineBranch'." -ForegroundColor Cyan
Write-Host '[Progress] If Git opens a Microsoft sign-in for Azure DevOps, use an account with access to that organization and permission to push. If asked for a directory, use the directory connected to the Azure DevOps organization; it is not necessarily any of the listed workload tenants. Ask the organization administrator if unsure.' -ForegroundColor Cyan
Write-Host '[Progress] Check the sign-in window destination before authenticating. The optional GitHub checkout is updated locally only during this step.' -ForegroundColor Cyan
Sync-M365DscPipelinePublicConfiguration -SourceRoot $sourceRepositoryRoot -TargetRoot $PipelineRepositoryPath -IncludeMetadata
if (-not [string]::IsNullOrWhiteSpace([string]$datum.Global.ProjectSettings.GithubLocalPath))
{
    $githubPath = [IO.Path]::GetFullPath([string]$datum.Global.ProjectSettings.GithubLocalPath, $sourceRepositoryRoot)
    $githubPath = Resolve-AzureDevOpsPipelineRepository -Path $githubPath -SourceRoot $sourceRepositoryRoot `
        -ExpectedRemote ([uri]$datum.Global.ProjectSettings.GitHubRepositoryUrl)
    $githubBranch = git -C $githubPath symbolic-ref --short HEAD
    if ($LASTEXITCODE -ne 0 -or $githubBranch -cne $PipelineBranch)
    {
        throw 'The GitHub source checkout must use the selected workload branch. Run import before configuring pipelines.'
    }
    Sync-M365DscPipelinePublicConfiguration -SourceRoot $sourceRepositoryRoot -TargetRoot $githubPath -IncludeMetadata
}
if ($customizeWorkload)
{
    Write-Host 'Configuring shared pipelines and credential initialization.' -ForegroundColor Yellow
    $azureConfiguration = Get-Content -LiteralPath (Join-Path $sourceRepositoryRoot 'source\Global\Azure.yml') -Raw |
        ConvertFrom-Yaml -Ordered -ErrorAction Stop
    $environments = @($azureConfiguration.Environments.Keys | ForEach-Object { [string]$_ })
    $tenantNames = @($environments | ForEach-Object { [string]$azureConfiguration.Environments[$_].AzTenantName } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    Sync-M365DscPipelineCredentialAssets -SourceRoot $sourceRepositoryRoot -TargetRoot $PipelineRepositoryPath -Branch $PipelineBranch
    $delivery = 'AzureDevOps'
    Set-M365DscPipelineConfiguration -RepositoryPath $PipelineRepositoryPath -EnvironmentName $environments `
        -PoolName $datum.Global.ProjectSettings.AgentPoolName -CredentialDelivery $delivery -TenantName $tenantNames
    $workloadContract = Get-M365DscWorkloadContract -RepositoryRoot $PipelineRepositoryPath
    $configurationPaths = @(Get-M365DscWorkloadConfigurationPaths -Contract $workloadContract)
    $pipelinePattern = '^' + [regex]::Escape($workloadContract.Prefix) + 'pipelines/(?:[^/]+/)*[^/]+\.yml$'
    $changedFiles = @(git -C $PipelineRepositoryPath diff --name-only | Where-Object {
        $_ -match $pipelinePattern -or $_ -in $configurationPaths
    })
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect configured pipeline YAML.' }
    $newPublicFiles = @(git -C $PipelineRepositoryPath ls-files --others --exclude-standard -- `
        $configurationPaths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect new public configuration files.' }
    $changedFiles = @(@($changedFiles) + $newPublicFiles | Select-Object -Unique)
    if ($changedFiles.Count)
    {
        git -C $PipelineRepositoryPath add -- $changedFiles
        if ($LASTEXITCODE -ne 0) { throw 'Could not stage configured pipeline YAML.' }
        git -C $PipelineRepositoryPath commit --only -m 'Configure shared pipelines and native credential initialization' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>' -- $changedFiles | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit configured pipeline YAML.' }
    }
    git -C $PipelineRepositoryPath push --no-force origin "HEAD:refs/heads/$PipelineBranch"
    if ($LASTEXITCODE -ne 0) { throw 'Could not push configured pipelines. The commit remains local; synchronize the branch and retry.' }
}
else
{
    Assert-M365DscWorkloadCodeUnmodified -RepositoryRoot $PipelineRepositoryPath
    Publish-M365DscPipelinePublicConfiguration -RepositoryRoot $PipelineRepositoryPath -Branch $PipelineBranch
    Write-Host 'Configuration published without injected assets, runtime fixes, pipeline rewrites or adapted worker credential delivery.' -ForegroundColor Cyan
}

# ----------------------------------------------------------
#                  Creating pipelines
# ----------------------------------------------------------

Write-Host 'Creating pipelines in project.'
$pipelineNames = 'build', 'deltaReport', 'export', 'push', 'reapply', 'test'
$repositoryName = $datum.Global.ProjectSettings.RepositoryName
$repo = Get-VSTeamGitRepository -Name $repositoryName -ProjectName $datum.Global.ProjectSettings.ProjectName
foreach ($pipelineName in $pipelineNames)
{
    $displayName = if ($pipelineName -eq 'winrmDiagnostics') { 'M365DSC WinRM Diagnostics' } else { "M365DSC $pipelineName" }
    $pipelinePath = Get-M365DscWorkloadPipelinePath -Contract $workloadContract -Name $pipelineName
    if (-not $customizeWorkload -and -not (Test-Path -LiteralPath (Join-Path $PipelineRepositoryPath $pipelinePath.Replace('/', '\')) -PathType Leaf))
    {
        Write-Warning "Upstream pipeline '$pipelinePath' is absent; no definition or replacement YAML will be created."
        continue
    }
    $existingPipeline = @(Invoke-VSTeamRequest -Area pipelines -Version 7.1 -Method Get -ProjectName $datum.Global.ProjectSettings.ProjectName |
            Select-Object -ExpandProperty value | Where-Object { $_.name -eq $displayName })
    if ($existingPipeline.Count -gt 1) { throw "More than one pipeline named '$displayName' exists." }
    if ($existingPipeline.Count -eq 1)
    {
        $definition = Invoke-VSTeamRequest -Area pipelines -Id $existingPipeline[0].id -Version 7.1 -Method Get -ProjectName $datum.Global.ProjectSettings.ProjectName
        $previousPath = if ($customizeWorkload) { "pipelines/Kdbx/$pipelineName.yml" } else { $pipelinePath }
        if (-not $definition.configuration.path -or
            ($definition.configuration.path -replace '\\', '/').TrimStart('/') -notin @($pipelinePath, $previousPath))
        {
            throw "Pipeline '$displayName' belongs to a different backend or YAML path. Use a separate Azure DevOps project; no existing pipeline credentials will be switched automatically."
        }
        Set-AzureDevOpsPipelineDefaultBranch -PipelineId $existingPipeline[0].id `
            -ProjectName $datum.Global.ProjectSettings.ProjectName -RepositoryId $repo.Id `
            -YamlPath $pipelinePath -Branch $PipelineBranch -PreviousYamlPath $previousPath
        Write-Host "Pipeline '$displayName' already exists in project '$($datum.Global.ProjectSettings.ProjectName)'."
        continue
    }

    Write-Host "Creating pipeline '$displayName' in project '$($datum.Global.ProjectSettings.ProjectName)'."
    New-AzureDevOpsBranchPipeline -Name $displayName -ProjectName $datum.Global.ProjectSettings.ProjectName `
        -RepositoryId $repo.Id -RepositoryName $repositoryName -YamlPath $pipelinePath `
        -Branch $PipelineBranch -QueueId $queue.id
}

Write-Host 'All done.'
