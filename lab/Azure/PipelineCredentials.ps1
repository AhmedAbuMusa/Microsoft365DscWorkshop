. "$PSScriptRoot\WorkloadContract.ps1"

function Get-M365DscPipelineCredentialAssetPaths
{
    @(
        'pipelines\credentialInitTemplate.yml'
        'pipelines\deltaReport.yml'
        'pipelines\scripts\PipelineCredentials.psm1'
        'pipelines\scripts\TestBuildRuntime.ps1'
        'pipelines\scripts\WorkloadKeyVault.psm1'
        'pipelines\scripts\DscRuntime.psm1'
        '.build\ConfigDataPreparation.ps1'
        '.build\Export\ExportTenantData.ps1'
        '.build\Export\DeltaReport.ps1'
        '.build\Export\DeltaReport.Helpers.ps1'
    )
}

function Get-M365DscPipelineCredentialAssetIssues
{
    param([Parameter(Mandatory)][string]$SourceRoot)
    $SourceRoot = (Get-M365DscWorkloadContract -RepositoryRoot $SourceRoot).Root
    foreach ($relativePath in Get-M365DscPipelineCredentialAssetPaths)
    {
        if (-not (Test-Path -LiteralPath (Join-Path $SourceRoot $relativePath) -PathType Leaf))
        {
            "Shared pipeline credential asset '$relativePath' is missing from '$SourceRoot'."
        }
    }
}

function Sync-M365DscPipelineCredentialAssets
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$TargetRoot,
        [Parameter(Mandatory)][string]$Branch
    )
    $source = (Resolve-Path -LiteralPath $SourceRoot -ErrorAction Stop).Path.TrimEnd('\')
    $target = (Resolve-Path -LiteralPath $TargetRoot -ErrorAction Stop).Path.TrimEnd('\')
    if ($target.Equals($source, [StringComparison]::OrdinalIgnoreCase) -or
        $target.StartsWith("$source\", [StringComparison]::OrdinalIgnoreCase))
    {
        throw 'KDBX worker artifacts must be published outside the development checkout.'
    }
    $contract = Get-M365DscWorkloadContract -RepositoryRoot $target
    if (-not $contract.IsLegacy)
    {
        $issues = @(Get-M365DscPipelineCredentialAssetIssues -SourceRoot $target)
        if ($issues.Count) { throw ($issues -join ' ') }
        Write-Host "[Workload contract v1] Runtime assets belong to the workload repository; no development-owned runtime files were copied."
        return
    }
    $source = (Get-M365DscWorkloadContract -RepositoryRoot $source).Root
    $legacyAssets = [ordered]@{
        'pipelines\scripts\PatchMicrosoft365DscAADGroupsSettings.ps1' = 'pipelines\scripts\PatchMicrosoft365DscAADGroupsSettings.ps1'
        '.build\LegacyDscModuleTasks.ps1' = 'pipelines\scripts\LegacyDscModuleTasks.ps1'
    }
    $issues = @(
        Get-M365DscPipelineCredentialAssetIssues -SourceRoot $source
        foreach ($relativePath in $legacyAssets.Values)
        {
            if (-not (Test-Path -LiteralPath (Join-Path $source $relativePath) -PathType Leaf))
            {
                "Legacy worker compatibility asset '$relativePath' is missing from '$source'."
            }
        }
    )
    if ($issues.Count) { throw ($issues -join ' ') }
    $gitRoot = git -C $target rev-parse --show-toplevel
    if ($LASTEXITCODE -ne 0 -or [IO.Path]::GetFullPath([string]$gitRoot).TrimEnd('\') -ne $target)
    {
        throw 'The KDBX pipeline target must be the root of a Git checkout.'
    }
    $currentBranch = git -C $target symbolic-ref --short HEAD
    if ($LASTEXITCODE -ne 0 -or $currentBranch -cne $Branch)
    {
        throw "The pipeline checkout must be on selected branch '$Branch' before publishing KDBX worker artifacts."
    }
    $existingDeltaReport = @(git -C $target ls-files -- 'pipelines/deltaReport.yml')
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the imported delta report workflow.' }
    $paths = @(Get-M365DscPipelineCredentialAssetPaths | Where-Object {
        $_ -ne 'pipelines\deltaReport.yml' -or -not $existingDeltaReport.Count
    }) + @($legacyAssets.Keys)
    $retiredPaths = @(
        'pipelines\Kdbx\build.yml', 'pipelines\Kdbx\buildTemplate.yml', 'pipelines\Kdbx\deltaReport.yml',
        'pipelines\Kdbx\deploymentTemplate.yml', 'pipelines\Kdbx\export.yml', 'pipelines\Kdbx\exportTemplate.yml',
        'pipelines\Kdbx\initTemplate.yml', 'pipelines\Kdbx\push.yml', 'pipelines\Kdbx\reapply.yml',
        'pipelines\Kdbx\test.yml', 'lab\Secrets\Kdbx\PipelineSecrets.psm1'
    )
    foreach ($relativePath in $paths)
    {
        $destination = Join-Path $target $relativePath
        $item = [IO.FileInfo]::new($destination)
        while ($item)
        {
            if ($item.Exists -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
            {
                throw "KDBX artifact destination '$destination' cannot traverse symbolic links or junctions."
            }
            $item = if ($item -is [IO.FileInfo]) { $item.Directory } else { $item.Parent }
        }
    }
    $gitPaths = @($paths | ForEach-Object { $_.Replace('\', '/') })
    $staged = @(git -C $target diff --cached --name-only)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect staged pipeline changes.' }
    if ($staged.Count) { throw 'Commit or unstage existing pipeline checkout changes before publishing KDBX worker artifacts.' }
    $retiredGitPaths = @($retiredPaths | ForEach-Object { $_.Replace('\', '/') })
    $changes = @(git -C $target status --porcelain --untracked-files=all -- $gitPaths $retiredGitPaths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect local KDBX worker artifact changes.' }
    if ($changes.Count) { throw 'Commit or stash existing KDBX worker artifact edits before publishing development-owned copies.' }
    $tracked = @(git -C $target ls-files -- $gitPaths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect tracked KDBX worker artifacts.' }
    foreach ($relativePath in $paths)
    {
        if ((Test-Path -LiteralPath (Join-Path $target $relativePath)) -and
            $relativePath.Replace('\', '/') -notin $tracked)
        {
            throw "Untracked KDBX artifact '$relativePath' already exists. It will not be overwritten."
        }
    }
    $retiredTracked = @(git -C $target ls-files -- $retiredGitPaths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect retired pipeline artifacts.' }
    if ($retiredTracked.Count)
    {
        git -C $target rm -- $retiredTracked | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not retire the tracked KDBX pipeline fork.' }
    }
    foreach ($relativePath in $paths)
    {
        $destination = Join-Path $target $relativePath
        $null = New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force
        $sourcePath = if ($legacyAssets.Contains($relativePath)) { $legacyAssets[$relativePath] } else { $relativePath }
        Copy-Item -LiteralPath (Join-Path $source $sourcePath) -Destination $destination -Force -ErrorAction Stop
    }
    git -C $target add -- $gitPaths
    if ($LASTEXITCODE -ne 0) { throw 'Could not stage the development-owned KDBX worker artifacts.' }
    $commitPaths = @($gitPaths) + @($retiredTracked)
    $staged = @(git -C $target diff --cached --name-only -- $commitPaths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect staged KDBX worker artifacts.' }
    if ($staged.Count)
    {
        git -C $target commit --only -m 'Initialize shared pipeline credential delivery and retire the KDBX workflow fork' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>' -- $commitPaths | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit the KDBX worker artifacts; inspect the pipeline checkout before retrying.' }
    }
    git -C $target push --no-force origin "HEAD:refs/heads/$Branch"
    if ($LASTEXITCODE -ne 0) { throw 'Could not push KDBX worker artifacts. The commit remains local; synchronize the selected branch and retry.' }
    Write-Host "[Credentials] Shared credential initialization and runtime hooks are published on '$Branch'. Existing pipeline workflows are not replaced. No database or operator provisioning files were copied."
}
