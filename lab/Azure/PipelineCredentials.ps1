. "$PSScriptRoot\WorkloadContract.ps1"

function Get-M365DscPipelineCredentialAssetPaths
{
    @(
        'pipelines\credentialInitTemplate.yml'
        'pipelines\deltaReport.yml'
        'pipelines\scripts\PipelineCredentials.psm1'
        'pipelines\scripts\TestBuildRuntime.ps1'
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

function ConvertTo-M365DscRetryingDependencyResolver
{
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Content)

    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Content, [ref]$null, [ref]$errors)
    if ($errors -or -not $ast.ParamBlock) { throw 'Cannot adapt an invalid dependency resolver or one without a parameter block.' }
    $newline = if ($Content.Contains("`r`n")) { "`r`n" } else { "`n" }
    $edits = [Collections.Generic.List[object]]::new()
    $helperCall = '. (Join-Path -Path $PSScriptRoot -ChildPath ''.build\PSResourceRetry.ps1'')'
    $helperCalls = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and
        $node.InvocationOperator -eq [Management.Automation.Language.TokenKind]::Dot -and
        $node.Extent.Text -eq $helperCall
    }, $true))
    if ($helperCalls.Count -gt 1) { throw 'The dependency resolver contains duplicate retry helper imports.' }
    if (-not $helperCalls.Count)
    {
        $edits.Add(@{ Start = $ast.ParamBlock.Extent.EndOffset; Length = 0; Text = "$newline$newline$helperCall" })
    }
    elseif ($helperCalls[0].Extent.StartOffset -lt $ast.ParamBlock.Extent.EndOffset)
    {
        throw 'The dependency resolver retry helper import is not after its parameter block.'
    }
    foreach ($variable in 'savePowerShellGetParameters', 'savePSResourceParameters')
    {
        $calls = @($ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -in 'Save-PSResource', 'Invoke-SavePSResourceWithRetry' -and
            $node.Extent.Text -match ('(?:@|-Parameters\s+\$)' + $variable + '(?:\s|$)')
        }, $true))
        if ($calls.Count -ne 1) { throw "Expected one dependency restore call for '$variable'; found $($calls.Count). No resolver changes were written." }
        $call = $calls[0]
        $replacement = 'Invoke-SavePSResourceWithRetry -Parameters $' + $variable +
            ' -ModuleName $' + $variable + '.Name -RetryCount 4 -RetryIntervalSeconds 30'
        $supported = @(
            "Save-PSResource @$variable"
            "Save-PSResource @$variable -ErrorVariable 'savePSResourceError'"
            ('Invoke-SavePSResourceWithRetry -Parameters $' + $variable + ' -ModuleName $' + $variable + '.Name')
            $replacement
        )
        if ($call.Extent.Text -cnotin $supported) { throw "Unsupported restore options for '$variable'; refusing to overwrite owner behavior." }
        $edits.Add(@{ Start = $call.Extent.StartOffset; Length = $call.Extent.EndOffset - $call.Extent.StartOffset; Text = $replacement })
    }
    $warnings = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.IfStatementAst] -and
        $node.Clauses[0].Item1.Extent.Text -eq '$savePSResourceError'
    }, $true))
    foreach ($warning in $warnings)
    {
        $expected = "if (`$savePSResourceError) { Write-Warning -Message 'Save-PSResource could not save (replace) one or more dependencies. This can be due to the module is loaded into the session (and referencing assemblies). Close the current session and open a new session and try again.' }"
        if (($warning.Extent.Text -replace '\s+', ' ') -cne $expected)
        {
            throw 'The dependency resolver has customized restore error handling; refusing to remove it.'
        }
        $lineStart = $Content.LastIndexOf("`n", $warning.Extent.StartOffset) + 1
        $start = if ($Content.Substring($lineStart, $warning.Extent.StartOffset - $lineStart).Trim().Length -eq 0) { $lineStart } else { $warning.Extent.StartOffset }
        $edits.Add(@{ Start = $start; Length = $warning.Extent.EndOffset - $start; Text = '' })
    }
    foreach ($edit in $edits | Sort-Object Start -Descending)
    {
        $Content = $Content.Remove($edit.Start, $edit.Length).Insert($edit.Start, $edit.Text)
    }
    $null = [Management.Automation.Language.Parser]::ParseInput($Content, [ref]$null, [ref]$errors)
    if ($errors) { throw 'Generated retrying dependency resolver failed PowerShell syntax validation.' }
    return $Content
}

function ConvertTo-M365DscLocalDeploymentTasks
{
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Content)

    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Content, [ref]$null, [ref]$errors)
    if ($errors) { throw 'Cannot adapt an invalid DSC task script.' }
    $tasks = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq 'task' -and
        $node.CommandElements[1].Extent.Text -eq 'StartDscConfiguration'
    }, $true))
    if ($tasks.Count -ne 1) { throw 'Expected exactly one StartDscConfiguration task; local deployment adaptation was not written.' }
    $original = 'Start-DscConfiguration -Path "$mofOutputDirectory\$environment" -Wait -Force -Verbose -ErrorAction Stop'
    $replacement = '& (Join-Path $ProjectPath ''pipelines\scripts\Start-LocalDscConfiguration.ps1'') -Path "$mofOutputDirectory\$environment" -Wait -Force -Verbose -ErrorAction Stop'
    $calls = @($tasks[0].FindAll({
        param($node)
        $node -is [Management.Automation.Language.CommandAst] -and (
            $node.GetCommandName() -eq 'Start-DscConfiguration' -or
            $node.Extent.Text.StartsWith('& (Join-Path $ProjectPath ''pipelines\scripts\Start-LocalDscConfiguration.ps1'')'))
    }, $true))
    if ($calls.Count -ne 2) { throw 'Expected the initial and retry DSC deployment calls; owner task behavior was not changed.' }
    foreach ($call in $calls | Sort-Object { $_.Extent.StartOffset } -Descending)
    {
        if ($call.Extent.Text -cnotin @($original, $replacement))
        {
            throw 'The DSC deployment call has custom parameters; refusing to replace its transport.'
        }
        $Content = $Content.Remove($call.Extent.StartOffset, $call.Extent.EndOffset - $call.Extent.StartOffset).Insert($call.Extent.StartOffset, $replacement)
    }
    $null = [Management.Automation.Language.Parser]::ParseInput($Content, [ref]$null, [ref]$errors)
    if ($errors) { throw 'Generated local DSC deployment tasks failed syntax validation.' }
    return $Content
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
        throw 'KDBX worker artifacts must be published outside the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper).'
    }
    $contract = Get-M365DscWorkloadContract -RepositoryRoot $target
    if (-not $contract.IsLegacy)
    {
        $issues = @(Get-M365DscPipelineCredentialAssetIssues -SourceRoot $target)
        if ($issues.Count) { throw ($issues -join ' ') }
        Write-Host "[Workload contract v1] Runtime assets belong to the workload repository; no [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)-owned runtime files were copied."
        return
    }
    $source = (Get-M365DscWorkloadContract -RepositoryRoot $source).Root
    $legacyAssets = [ordered]@{
        'pipelines\scripts\PatchMicrosoft365DscAADGroupsSettings.ps1' = 'pipelines\scripts\PatchMicrosoft365DscAADGroupsSettings.ps1'
        '.build\LegacyDscModuleTasks.ps1' = 'pipelines\scripts\LegacyDscModuleTasks.ps1'
        '.build\PSResourceRetry.ps1' = '.build\PSResourceRetry.ps1'
        'pipelines\scripts\Start-LocalDscConfiguration.ps1' = 'pipelines\scripts\Start-LocalDscConfiguration.ps1'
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
        throw "The workload checkout must be on selected branch '$Branch' before publishing KDBX worker artifacts."
    }
    $existingDeltaReport = @(git -C $target ls-files -- 'pipelines/deltaReport.yml')
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the imported delta report workflow.' }
    $paths = @(Get-M365DscPipelineCredentialAssetPaths | Where-Object {
        $_ -ne 'pipelines\deltaReport.yml' -or -not $existingDeltaReport.Count
    }) + @($legacyAssets.Keys)
    $resolverPath = Join-Path $target 'Resolve-Dependency.ps1'
    $hasResolver = Test-Path -LiteralPath $resolverPath -PathType Leaf
    if ($hasResolver) { $paths += 'Resolve-Dependency.ps1' }
    $taskPath = Join-Path $target '.build\DscConfigurationTasks.ps1'
    $hasTasks = Test-Path -LiteralPath $taskPath -PathType Leaf
    if ($hasTasks) { $paths += '.build\DscConfigurationTasks.ps1' }
    $retiredPaths = @(
        'pipelines\scripts\WorkloadKeyVault.psm1',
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
    if ($staged.Count) { throw 'Commit or unstage existing workload checkout changes before publishing KDBX worker artifacts.' }
    $retiredGitPaths = @($retiredPaths | ForEach-Object { $_.Replace('\', '/') })
    $changes = @(git -C $target status --porcelain --untracked-files=all -- $gitPaths $retiredGitPaths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect local KDBX worker artifact changes.' }
    if ($changes.Count) { throw 'Commit or stash existing KDBX worker artifact edits before publishing [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)-owned copies.' }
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
    $resolverContent = if ($hasResolver)
    {
        ConvertTo-M365DscRetryingDependencyResolver -Content (Get-Content -LiteralPath $resolverPath -Raw -ErrorAction Stop)
    }
    else
    {
        Write-Host '[Compatibility] No Resolve-Dependency.ps1 exists; no dependency resolver was adapted.'
    }
    $taskContent = if ($hasTasks)
    {
        ConvertTo-M365DscLocalDeploymentTasks -Content (Get-Content -LiteralPath $taskPath -Raw -ErrorAction Stop)
    }
    else
    {
        Write-Host '[Compatibility] No DSC task script exists; no local deployment calls were adapted.'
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
        if ($relativePath -in 'Resolve-Dependency.ps1', '.build\DscConfigurationTasks.ps1')
        {
            $adaptedPath = Join-Path $target $relativePath
            $adaptedContent = if ($relativePath -eq 'Resolve-Dependency.ps1') { $resolverContent } else { $taskContent }
            $originalBytes = [IO.File]::ReadAllBytes($adaptedPath)
            $hasBom = $originalBytes.Length -ge 3 -and $originalBytes[0] -eq 239 -and $originalBytes[1] -eq 187 -and $originalBytes[2] -eq 191
            [IO.File]::WriteAllText($adaptedPath, $adaptedContent, [Text.UTF8Encoding]::new($hasBom))
            continue
        }
        $destination = Join-Path $target $relativePath
        $null = New-Item -ItemType Directory -Path (Split-Path $destination -Parent) -Force
        $sourcePath = if ($legacyAssets.Contains($relativePath)) { $legacyAssets[$relativePath] } else { $relativePath }
        Copy-Item -LiteralPath (Join-Path $source $sourcePath) -Destination $destination -Force -ErrorAction Stop
    }
    git -C $target add -- $gitPaths
    if ($LASTEXITCODE -ne 0) { throw 'Could not stage the [Orchestrator/Bootstrapper](../../docs/Glossary.md#orchestrator-bootstrapper)-owned KDBX worker artifacts.' }
    $commitPaths = @($gitPaths) + @($retiredTracked)
    $staged = @(git -C $target diff --cached --name-only -- $commitPaths)
    if ($LASTEXITCODE -ne 0) { throw 'Could not inspect staged KDBX worker artifacts.' }
    if ($staged.Count)
    {
        git -C $target commit --only -m 'Initialize shared pipeline credential delivery and retire the KDBX workflow fork' `
            -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>' -- $commitPaths | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit the KDBX worker artifacts; inspect the workload checkout before retrying.' }
    }
    git -C $target push --no-force origin "HEAD:refs/heads/$Branch"
    if ($LASTEXITCODE -ne 0) { throw 'Could not push KDBX worker artifacts. The commit remains local; synchronize the selected branch and retry.' }
    Write-Host "[Credentials] Shared credential initialization and runtime hooks are published on '$Branch'. Existing pipeline workflows are not replaced. No database or operator provisioning files were copied."
}
