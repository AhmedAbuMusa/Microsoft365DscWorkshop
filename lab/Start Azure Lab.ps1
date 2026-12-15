<#
.SYNOPSIS
    Imports the workshop repository into Azure DevOps and provisions the Azure lab.

.DESCRIPTION
    Reads configuration from source/Global/ProjectSettings.yml and source/Global/Azure.yml,
    then runs the Azure preparation, dependency, tenant, project, VM, and agent setup steps.
    Tenant administrator sign-in and consent remain interactive.

.NOTES
    Run from a fresh elevated PowerShell 7.6.10 or later session. Set all configuration
    values in the two YAML files before starting. If a run fails, rerun this script to
    resume from the failed stage; use -Restart to discard its saved progress and start over.
    Use -ForceDependencyRestore only when dependency packages must also be refreshed.
    Provisioning scripts, configuration, helpers, templates, and dependencies always
    come from this [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper). The workload checkout supplies pipeline content
    only; its build and provisioning scripts are never executed by this bootstrap.
    Every start lists GitHub branches and synchronizes the runner's selected pipeline
    branch into Azure DevOps and its local checkout. A changed development revision repeats local preparation and build setup,
    not successful tenant, DevOps, VM, or agent provisioning. Completed checkpoints
    are retained per deployment. Configuration changes invalidate affected phases;
    -Restart archives the current checkpoint before starting over.
    Routine output is written to a private, timestamped log under
    %LOCALAPPDATA%\Microsoft365DscWorkshop\AzureLabBootstrap\Logs.
    CustomizeWorkload defaults to false in operator ProjectSettings.yml. Workload
    code and native credential delivery remain unchanged unless explicitly enabled.
    Public YAML values and available KDBX identifiers are always populated.
#>

[CmdletBinding()]
param
(
    [Parameter()]
    [switch]$Restart,

    [Parameter()]
    [switch]$ForceDependencyRestore,

    [ValidateSet('Kdbx')]
    [string]$SecretBackend = 'Kdbx',

    [string]$SecretStorePath
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\InteractiveInput.ps1"
. "$PSScriptRoot\BootstrapCheckpointStore.ps1"
. "$PSScriptRoot\Azure\PipelineCredentials.ps1"
. "$PSScriptRoot\Azure\PipelineConfiguration.ps1"
$script:BootstrapPhase = 0
$script:BootstrapPhaseCount = 13
$script:BootstrapCheckpointLease = $null
$script:BootstrapCheckpointStoreDirectory = $null
$script:BootstrapLegacyCheckpointPath = $null
$script:BootstrapIdentityNames = @{}
$previousSecretBackend = $env:M365DSC_SECRET_BACKEND

Import-Module "$PSScriptRoot\BootstrapLogging.psm1" -ErrorAction Stop
$script:BootstrapLogPath = Initialize-M365DscBootstrapLog
Write-Host "Detailed bootstrap log: $script:BootstrapLogPath" -ForegroundColor DarkCyan

function Get-BootstrapPhaseNarrative
{
    param([int]$Index)
    switch ($Index)
    {
        1 { @{ Intent = 'Ensure the [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) has all required dependency versions.'; Success = '[Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) dependencies are ready.' } }
        2 { @{ Intent = 'Read project settings, unlock the selected secret backend, and validate tenant configuration.'; Success = 'Project settings and tenant configuration are validated.' } }
        3 { @{ Intent = 'Reuse the unlocked KDBX operator database.'; Success = 'KDBX credentials are ready.' } }
        4 { @{ Intent = 'Select a GitHub pipeline branch and synchronize it into Azure DevOps and the local clone while preserving local configuration.'; Success = 'The selected GitHub branch is integrated; Azure DevOps and the local clone are synchronized.' } }
        5 { @{ Intent = 'Verify upstream pipeline inputs and any explicitly enabled workload adaptations.'; Success = 'Required pipeline inputs are available.' } }
        6 { @{ Intent = 'Prepare machine-wide tooling and Git settings required by the Azure lab.'; Success = 'Machine preparation completed.' } }
        7 { @{ Intent = 'Fill existing workload YAML values and available KDBX identifiers without changing template schemas.'; Success = 'Public workload configuration is synchronized.' } }
        8 { @{ Intent = 'Run [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper)-owned Azure build initialization to prepare provisioning configuration data.'; Success = '[Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) Azure build initialization completed.' } }
        9 { @{ Intent = 'Register tenant applications, grant required permissions, and persist their credentials.'; Success = 'Application registration and credential storage completed for the selected tenants.' } }
        10 { @{ Intent = 'Test tenant application authentication and confirm tenant/subscription context matches.'; Success = 'All selected tenant application connection tests passed.' } }
        11 { @{ Intent = 'Configure Azure DevOps metadata; adapt workloads and publish pipeline credentials only when explicitly enabled.'; Success = 'Azure DevOps configuration matches the selected publication mode.' } }
        12 { @{ Intent = 'Create or reuse Azure worker VMs for each environment. Running VMs incur Azure charges.'; Success = 'Worker VM provisioning completed.' } }
        13 { @{ Intent = 'Install and configure Azure DevOps agents on the worker VMs.'; Success = 'Worker agent configuration completed.' } }
    }
}

function Write-BootstrapStatus
{
    param([string]$Message, [string]$Color = 'Cyan')
    Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message $Message -Level Phase
    Write-Host $Message -ForegroundColor $Color
}

function Invoke-BootstrapChildScript
{
    param([Parameter(Mandatory)][string]$Path, [hashtable]$Arguments = @{})
    $startInfo = [Diagnostics.ProcessStartInfo]::new($script:pwshCommand.Source)
    $startInfo.UseShellExecute = $false
    $startInfo.WorkingDirectory = (Get-Location).ProviderPath
    # A machine-level BuildEnvironment marks a worker agent; the orchestrator's builds must not behave as a worker build.
    [void]$startInfo.Environment.Remove('BuildEnvironment')
    $encodedArguments = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(
        ($Arguments | ConvertTo-Json -Depth 5 -Compress)))
    foreach ($argument in @('-NoLogo', '-NoProfile', '-File', "$PSScriptRoot\Invoke Bootstrap Child.ps1",
            '-ScriptPath', $Path, '-EncodedArguments', $encodedArguments, '-LogPath', $script:BootstrapLogPath))
    {
        $startInfo.ArgumentList.Add($argument)
    }
    # Inherit the console so child Read-Host and authentication prompts stay interactive.
    $process = [Diagnostics.Process]::Start($startInfo)
    try
    {
        $process.WaitForExit()
        $script:LASTEXITCODE = $process.ExitCode
        if ($process.ExitCode -eq 130) { throw [OperationCanceledException]::new('Input cancelled in the bootstrap child process.') }
    }
    finally { $process.Dispose() }
}

function Write-BootstrapPhase
{
    param
    (
        [Parameter(Mandatory)]
        [ValidateRange(1, 13)]
        [int]$Index,

        [Parameter(Mandatory)]
        [string]$Description
    )

    $script:BootstrapPhase = $Index
    $script:BootstrapPhaseStartedAt = [DateTimeOffset]::Now
    $script:BootstrapPhaseTimer = [Diagnostics.Stopwatch]::StartNew()
    $script:BootstrapPhaseFailureMessage = $null
    $script:BootstrapPhaseNarrative = Get-BootstrapPhaseNarrative -Index $Index
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    Write-BootstrapStatus -Message ('Phase {0:D2}/{1:D2}: {2}' -f $Index, $script:BootstrapPhaseCount, $Description)
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    Write-BootstrapStatus -Message ('Started: {0}' -f $script:BootstrapPhaseStartedAt.ToString('yyyy-MM-dd HH:mm:ss.fff zzz'))
    Write-BootstrapStatus -Message "Intent: $($script:BootstrapPhaseNarrative.Intent)"
}

function Complete-BootstrapPhase
{
    param
    (
        [Parameter(Mandatory)]
        [ValidateSet('Completed', 'Failed', 'Skipped', 'Cancelled')]
        [string]$Status
    )

    $script:BootstrapPhaseTimer.Stop()
    $finishedAt = [DateTimeOffset]::Now
    $color = if ($Status -eq 'Failed') { 'Red' } elseif ($Status -eq 'Skipped') { 'DarkGray' } elseif ($Status -eq 'Cancelled') { 'Yellow' } else { 'Green' }
    Write-BootstrapStatus -Message ('Phase {0:D2}/{1:D2} finished: {2} | Status: {3} | Elapsed: {4:F3}s' -f
        $script:BootstrapPhase, $script:BootstrapPhaseCount, $finishedAt.ToString('yyyy-MM-dd HH:mm:ss.fff zzz'),
        $Status, $script:BootstrapPhaseTimer.Elapsed.TotalSeconds) -Color $color
    $summary = switch ($Status)
    {
        Completed { $script:BootstrapPhaseNarrative.Success }
        Skipped { 'Previously satisfied; no work repeated.' }
        Failed { "Not completed: $script:BootstrapPhaseFailureMessage Rerun bootstrap to retry; see the detailed log." }
        Cancelled { 'Cancelled by the operator. Completed checkpoints are retained; rerun bootstrap when ready.' }
    }
    Write-BootstrapStatus -Message "Result: $summary" -Color $color
}

function Assert-FreshAzureSession
{
    $loadedAzAccounts = Get-Module -Name Az.Accounts
    $assemblyLoading = [AppDomain]::CurrentDomain.GetAssemblies() |
        Where-Object { $_.GetName().Name -eq 'Microsoft.Azure.PowerShell.AssemblyLoading' } |
        Select-Object -First 1

    if ($loadedAzAccounts -or $assemblyLoading)
    {
        throw 'This bootstrap requires a fresh elevated PowerShell 7 session. Az.Accounts or its assembly is already loaded; close this session and start a new elevated session before running the bootstrap.'
    }
}

function Add-BicepInstallDirectoriesToPath
{
    [CmdletBinding()]
    param
    (
        [Parameter()]
        [string[]]$ExecutablePaths = @(
            (Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Programs\Bicep CLI\bicep.exe')
            (Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Microsoft\WinGet\Links\bicep.exe')
        )
    )

    foreach ($executablePath in $ExecutablePaths)
    {
        if (-not (Test-Path -LiteralPath $executablePath -PathType Leaf))
        {
            continue
        }

        $installDirectory = Split-Path -Path $executablePath -Parent
        $pathEntries = @($env:PATH -split [regex]::Escape([string][IO.Path]::PathSeparator))
        if ($installDirectory -notin $pathEntries)
        {
            $env:PATH = "$installDirectory$([IO.Path]::PathSeparator)$env:PATH"
        }
    }
}

function Install-BicepCliFromRelease
{
    [CmdletBinding()]
    param()

    $architecture = switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)
    {
        X64 { 'x64' }
        Arm64 { 'arm64' }
        default { throw "Bicep CLI download is not supported for Windows architecture '$([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)'." }
    }
    $installDirectory = Join-Path $env:LOCALAPPDATA 'Programs\Bicep CLI'
    $executablePath = Join-Path $installDirectory 'bicep.exe'
    $temporaryPath = Join-Path $installDirectory "bicep-download-$([guid]::NewGuid().ToString('N')).exe"
    $downloadUri = "https://github.com/Azure/bicep/releases/latest/download/bicep-win-$architecture.exe"

    Write-Host "Winget is unavailable. Installing Bicep CLI from '$downloadUri' to '$executablePath'."
    New-Item -ItemType Directory -Path $installDirectory -Force -ErrorAction Stop | Out-Null
    try
    {
        Invoke-WebRequest -Uri $downloadUri -OutFile $temporaryPath -TimeoutSec 300 -ErrorAction Stop
        $versionCheck = Start-Process -FilePath $temporaryPath -ArgumentList '--version' -NoNewWindow -Wait -PassThru -ErrorAction Stop
        if ($versionCheck.ExitCode -ne 0)
        {
            throw "Downloaded Bicep CLI failed its version check with exit code $($versionCheck.ExitCode)."
        }
        Move-Item -LiteralPath $temporaryPath -Destination $executablePath -ErrorAction Stop
    }
    finally
    {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf)
        {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}

function Save-BootstrapCheckpoint
{
    $rootVariable = Get-Variable -Name repositoryRoot -ErrorAction SilentlyContinue
    if ($rootVariable -and -not [string]::IsNullOrWhiteSpace($rootVariable.Value))
    {
        $contextArguments = @{ RepositoryRoot = $rootVariable.Value }
        $backendVariable = Get-Variable -Name SecretBackend -ErrorAction SilentlyContinue
        if ($backendVariable -and -not [string]::IsNullOrWhiteSpace($backendVariable.Value))
        {
            $contextArguments.SecretBackend = $backendVariable.Value
        }
        $context = Get-M365DscBootstrapCheckpointContext @contextArguments
        if ($context) { $script:BootstrapCheckpoint.StatusContext = $context }
    }
    $checkpointDirectory = Split-Path -Path $script:BootstrapCheckpointPath -Parent
    $null = New-Item -ItemType Directory -Path $checkpointDirectory -Force -ErrorAction Stop
    $temporaryPath = "$($script:BootstrapCheckpointPath).$PID.tmp"
    $script:BootstrapCheckpoint |
        ConvertTo-Json -Depth 10 |
        Set-Content -LiteralPath $temporaryPath -Encoding utf8 -ErrorAction Stop
    Move-Item -LiteralPath $temporaryPath -Destination $script:BootstrapCheckpointPath -Force -ErrorAction Stop
    $storeVariable = Get-Variable -Name BootstrapCheckpointStoreDirectory -Scope Script -ErrorAction SilentlyContinue
    if ($storeVariable -and $storeVariable.Value -and $script:BootstrapCheckpoint['DeploymentId'])
    {
        Set-M365DscBootstrapCheckpointBinding -RepositoryRoot $rootVariable.Value `
            -CheckpointDirectory $storeVariable.Value -DeploymentId $script:BootstrapCheckpoint.DeploymentId `
            -Context $script:BootstrapCheckpoint.StatusContext
        if ($script:BootstrapLegacyCheckpointPath)
        {
            Complete-M365DscBootstrapCheckpointMigration -CheckpointDirectory $storeVariable.Value `
                -LegacyPath $script:BootstrapLegacyCheckpointPath -CheckpointPath $script:BootstrapCheckpointPath
            $script:BootstrapLegacyCheckpointPath = $null
        }
    }
}

function Update-BootstrapCheckpointSchema
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Checkpoint
    )

    switch ([int]$Checkpoint['SchemaVersion'])
    {
        { $_ -in 1, 2, 3 }
        {
            $Checkpoint['CompletedStages'] = @($Checkpoint['CompletedStages'] | Where-Object {
                    $_ -notin @('prepare-machine', 'verify-import', 'restore-target-dependencies', 'initialize-target-build', 'configure-devops')
                })
            $Checkpoint['SchemaVersion'] = 4
            return $true
        }
        4
        {
            return $false
        }
        default
        {
            throw 'The checkpoint schema version is not supported.'
        }
    }
}

function Set-BootstrapStageState
{
    param
    (
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [ValidateSet('Running', 'Completed', 'Failed', 'Cancelled')]
        [string]$Status
    )

    if (-not $script:BootstrapCheckpoint['StageStates'])
    {
        $script:BootstrapCheckpoint['StageStates'] = @{}
    }
    $process = [Diagnostics.Process]::GetCurrentProcess()
    try
    {
        $script:BootstrapCheckpoint.StageStates[$Name] = @{
            Status = $Status
            UpdatedAtUtc = [DateTime]::UtcNow.ToString('o')
            ProcessId = $PID
            ProcessStartTimeUtc = $process.StartTime.ToUniversalTime().ToString('o')
        }
    }
    finally { $process.Dispose() }
}

function Invoke-BootstrapStage
{
    param
    (
        [Parameter(Mandatory)]
        [ValidateRange(3, 13)]
        [int]$Index,

        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [string]$Description,

        [Parameter(Mandatory)]
        [scriptblock]$Action,

        [switch]$AlwaysRun
    )

    Write-BootstrapPhase -Index $Index -Description $Description
    $phaseStatus = 'Failed'
    try
    {
        if (-not $AlwaysRun -and $Name -in $script:BootstrapCheckpoint.CompletedStages)
        {
            $phaseLabel = '{0:D2}/{1:D2}' -f $Index, $script:BootstrapPhaseCount
            Write-Host "Skipping completed phase $phaseLabel`: $Description" -ForegroundColor DarkGray
            $phaseStatus = 'Skipped'
            return
        }
        $script:BootstrapCheckpoint.CurrentStage = $Name
        Set-BootstrapStageState -Name $Name -Status Running
        Save-BootstrapCheckpoint
        & $Action *>&1 | Write-M365DscBootstrapOutput -LogPath $script:BootstrapLogPath
        $script:BootstrapCheckpoint.CompletedStages = @(
            $script:BootstrapCheckpoint.CompletedStages
            $Name
        ) | Select-Object -Unique
        $script:BootstrapCheckpoint.CurrentStage = $null
        Set-BootstrapStageState -Name $Name -Status Completed
        Save-BootstrapCheckpoint
        $phaseStatus = 'Completed'
    }
    catch
    {
        $script:BootstrapPhaseFailureMessage = $_.Exception.Message
        if (Test-M365DscInputCancellation -ErrorRecord $_)
        {
            $phaseStatus = 'Cancelled'
        }
        try
        {
            $script:BootstrapCheckpoint.CompletedStages = @(
                $script:BootstrapCheckpoint.CompletedStages | Where-Object { $_ -ne $Name }
            )
            $script:BootstrapCheckpoint.CurrentStage = $Name
            Set-BootstrapStageState -Name $Name -Status $phaseStatus
            Save-BootstrapCheckpoint
        }
        catch
        {
            Write-Warning 'Unable to persist the bootstrap stage outcome; the saved checkpoint may be stale.' -WarningAction Continue
        }
        if ($phaseStatus -eq 'Cancelled')
        {
            Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message 'Input cancelled by the operator.' -Level Phase
        }
        else { Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message "$($_ | Out-String)`n$($_.Exception)`n$($_.ScriptStackTrace)" -Level Error }
        throw
    }
    finally
    {
        Complete-BootstrapPhase -Status $phaseStatus
    }
}

function Update-BootstrapRepositoryCheckpoint
{
    param
    (
        [Parameter(Mandatory)]
        [string]$Commit
    )

    if ($script:BootstrapCheckpoint['RepositoryCommit'] -eq $Commit)
    {
        return
    }

    $script:BootstrapCheckpoint.CompletedStages = @($script:BootstrapCheckpoint.CompletedStages | Where-Object {
            $_ -notin @('verify-import', 'prepare-machine', 'restore-target-dependencies', 'initialize-target-build')
        })
    $script:BootstrapCheckpoint['RepositoryCommit'] = $Commit
    Save-BootstrapCheckpoint
    Write-Host 'Development revision changed; local preparation, pipeline configuration, and development build initialization will be rechecked. Successful tenant, DevOps, VM, and agent phases remain completed; use -Restart to rerun them.' -ForegroundColor Yellow
}

function Update-BootstrapPipelineBranchCheckpoint
{
    param([Parameter(Mandatory)][string]$Branch)
    if ($script:BootstrapCheckpoint['PipelineBranch'] -ceq $Branch) { return }
    $script:BootstrapCheckpoint.CompletedStages = @($script:BootstrapCheckpoint.CompletedStages | Where-Object {
            $_ -notin @('verify-import', 'configure-devops')
        })
    $script:BootstrapCheckpoint['PipelineBranch'] = $Branch
    Save-BootstrapCheckpoint
    Write-Host "Selected pipeline branch: $Branch. Pipeline configuration will be rechecked; completed tenant, VM, and agent provisioning are retained." -ForegroundColor Cyan
}

function Update-BootstrapPipelineCredentialCheckpoint
{
    param(
        [Parameter(Mandatory)][string]$Revision,
        [string]$SecretStorePath
    )
    if ($SecretStorePath)
    {
        $storeHash = (Get-FileHash -LiteralPath $SecretStorePath -Algorithm SHA256 -ErrorAction Stop).Hash
        $Revision = Get-M365DscBootstrapStoreHash @{ Assets = $Revision; SecretStore = $storeHash }
    }
    if ($script:BootstrapCheckpoint['PipelineCredentialAssetRevision'] -eq $Revision) { return }
    $script:BootstrapCheckpoint.CompletedStages = @($script:BootstrapCheckpoint.CompletedStages | Where-Object { $_ -ne 'configure-devops' })
    if ($script:BootstrapCheckpoint.StageStates)
    {
        $script:BootstrapCheckpoint.StageStates.Remove('configure-devops')
    }
    $script:BootstrapCheckpoint['PipelineCredentialAssetRevision'] = $Revision
    Save-BootstrapCheckpoint
    Write-Host '[Credentials] Shared pipeline credential assets or the operator credential database changed. Pipeline configuration and YAML previews will be rechecked; completed tenant, VM, and agent work is retained.' -ForegroundColor Cyan
}

function Get-BootstrapIdentityHash
{
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Identity)
    $json = ConvertTo-Json -InputObject $Identity -Depth 10 -Compress
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.Encoding]::UTF8.GetBytes($json)
        )).ToLowerInvariant()
}

function Update-BootstrapProjectRecoveryCheckpoint
{
    param(
        [Parameter(Mandatory)][object]$Settings,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Identity
    )
    if ([string]$Settings.OrganizationName -ne $script:OrganizationName -or
        [string]$Settings.RepositoryName -ne $script:RepositoryName)
    {
        throw 'Project recovery unexpectedly changed the Azure DevOps organization or repository.'
    }
    $projectName = [string](Get-RequiredConfigurationValue -Configuration $Settings -Name ProjectName -Path 'ProjectSettings.yml: ProjectName')
    $localPath = [IO.Path]::GetFullPath([string](Get-RequiredConfigurationValue -Configuration $Settings -Name LocalPath -Path 'ProjectSettings.yml: LocalPath'))
    if ($projectName -eq $script:ProjectName -and $localPath -eq $resolvedLocalPath) { return $false }

    $Identity.ProjectName = $projectName
    $Identity.LocalPath = $localPath
    $identityHash = Get-BootstrapIdentityHash -Identity $Identity
    $deploymentId = Get-M365DscBootstrapDeploymentId -Identity $Identity
    $configurationHashes = Get-M365DscBootstrapConfigurationHashes -Identity $Identity -IdentityNames $script:BootstrapIdentityNames
    if ($script:BootstrapCheckpoint['DeploymentId'] -eq $deploymentId)
    {
        $null = Update-M365DscBootstrapCheckpointConfiguration -Checkpoint $script:BootstrapCheckpoint -ConfigurationHashes $configurationHashes
        $script:BootstrapCheckpoint.Fingerprint = $identityHash
    }
    else
    {
        $storeDirectory = if ($script:BootstrapCheckpointStoreDirectory) { $script:BootstrapCheckpointStoreDirectory }
            else { Split-Path $script:BootstrapCheckpointPath -Parent }
        $plan = Get-M365DscBootstrapCheckpointPlan -Identity $Identity -LegacyFingerprint $identityHash `
            -RepositoryRoot $repositoryRoot -CheckpointDirectory $storeDirectory -Restart
        if ($script:BootstrapCheckpointLease) { $script:BootstrapCheckpointLease.Dispose() }
        $script:BootstrapCheckpointLease = $plan.Lease
        $script:BootstrapCheckpointStoreDirectory = $storeDirectory
        $script:BootstrapCheckpointPath = $plan.Path
        $script:BootstrapCheckpoint = $plan.Checkpoint
        $script:BootstrapLegacyCheckpointPath = $plan.LegacyPath
        $null = Update-M365DscBootstrapCheckpointConfiguration -Checkpoint $script:BootstrapCheckpoint -ConfigurationHashes $configurationHashes
    }
    $script:BootstrapCheckpoint.CurrentStage = 'import-repository'
    Set-BootstrapStageState -Name import-repository -Status Running
    $script:ProjectName = $projectName
    $script:ResolvedLocalPath = $localPath
    Save-BootstrapCheckpoint
    Write-Host "[Project recovery] Selected '$projectName' at '$localPath'. The current deployment checkpoint will recheck affected provisioning; other deployments and Azure resources are retained." -ForegroundColor Yellow
    return $true
}

function ConvertTo-SecureStringFromOperatorStore
{
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingConvertToSecureStringWithPlainText',
        '',
        Justification = 'The build-agent password is retrieved from KDBX and passed as a SecureString to the VM script.'
    )]
    param
    (
        [Parameter(Mandatory)]
        [string]$Value
    )

    ConvertTo-SecureString -String $Value -AsPlainText -Force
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

function Test-SourceDependencyRestoreComplete
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$RepositoryRoot,

        [Parameter(Mandatory)]
        [string]$RequiredModulesPath,

        [switch]$ForceRestore
    )

    if ($ForceRestore)
    {
        Write-Verbose 'Dependency restoration was explicitly requested.'
        return $false
    }

    $requiredModulesManifestPath = Join-Path -Path $RepositoryRoot -ChildPath 'RequiredModules.psd1'
    $resolverDefaultsPath = Join-Path -Path $RepositoryRoot -ChildPath 'Resolve-Dependency.psd1'
    if (-not (Test-Path -LiteralPath $requiredModulesManifestPath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $resolverDefaultsPath -PathType Leaf))
    {
        Write-Verbose 'Dependency manifests are missing; dependency restore is required.'
        return $false
    }

    $requiredModules = Import-PowerShellDataFile -Path $requiredModulesManifestPath
    $resolverDefaults = Import-PowerShellDataFile -Path $resolverDefaultsPath
    $availableModules = @(
        Get-Module -ListAvailable |
            Where-Object { $_.ModuleBase.StartsWith($RequiredModulesPath, [StringComparison]::OrdinalIgnoreCase) }
    )
    $requirements = [System.Collections.Generic.List[object]]::new()

    foreach ($requiredModule in $requiredModules.GetEnumerator() | Where-Object Key -ne 'PSDependOptions')
    {
        $version = if ($requiredModule.Value -is [System.Collections.IDictionary])
        {
            [string]$requiredModule.Value.Version
        }
        else
        {
            [string]$requiredModule.Value
        }

        $requirements.Add(@{
                Name    = $requiredModule.Key
                Version = $version
            })
    }

    $requirements.Add(@{ Name = 'PSDepend'; Version = 'latest' })
    if ($resolverDefaults.WithYAML)
    {
        $requirements.Add(@{ Name = 'PowerShell-Yaml'; Version = 'latest' })
    }
    if ($resolverDefaults.UsePSResourceGet)
    {
        $requirements.Add(@{
                Name    = 'Microsoft.PowerShell.PSResourceGet'
                Version = [string]$resolverDefaults.PSResourceGetVersion
            })
    }
    if ($resolverDefaults.UsePowerShellGetCompatibilityModule)
    {
        $requirements.Add(@{
                Name    = 'PowerShellGet'
                Version = [string]$resolverDefaults.UsePowerShellGetCompatibilityModuleVersion
            })
    }

    foreach ($requirement in $requirements)
    {
        $moduleMatches = @($availableModules | Where-Object Name -eq $requirement.Name)
        if ($moduleMatches.Count -eq 0)
        {
            Write-Verbose "Required module '$($requirement.Name)' is not installed in '$RequiredModulesPath'."
            return $false
        }
        if ([string]::IsNullOrWhiteSpace($requirement.Version) -or $requirement.Version -eq 'latest')
        {
            continue
        }

        $matchingVersion = $false
        foreach ($module in $moduleMatches)
        {
            $installedVersion = [string]$module.Version
            $prerelease = [string]$module.PrivateData.PSData.Prerelease
            if ($prerelease)
            {
                $installedVersion = '{0}-{1}' -f $installedVersion, $prerelease
            }
            if ($installedVersion -eq $requirement.Version)
            {
                $matchingVersion = $true
                break
            }
        }
        if (-not $matchingVersion)
        {
            Write-Verbose "Required module '$($requirement.Name)' version '$($requirement.Version)' is not installed in '$RequiredModulesPath'."
            return $false
        }
    }

    return $true
}

function Get-ImportedAzureScriptIssues
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$RepositoryPath,

        [Parameter()]
        [string]$Revision
    )

    $requiredScripts = @(
        @{ Path = 'lab\Azure\00 Prep.ps1'; Parameter = 'ProjectName' }
        @{ Path = 'lab\Azure\30 Create Agent VMs.ps1'; Parameter = 'BuildAgentPassword' }
        @{ Path = 'lab\Azure\31 Agent Setup.ps1'; Parameter = 'EnvironmentName' }
        @{ Path = 'lab\Secrets\SecretBackend.psm1'; RequiredPattern = 'function Get-M365DscProjectSecrets' }
        @{ Path = 'lab\Secrets\Kdbx\Store.psm1'; RequiredPattern = 'function Open-M365DscSecretStore' }
        @{ Path = 'lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1'; Parameter = 'EnvironmentName' }
    )
    $issues = [System.Collections.Generic.List[string]]::new()

    foreach ($scriptAndParameter in $requiredScripts)
    {
        $scriptPath = Join-Path -Path $RepositoryPath -ChildPath $scriptAndParameter.Path
        if ($Revision)
        {
            $gitPath = $scriptAndParameter.Path -replace '\\', '/'
            $scriptContent = & $script:GitCommand.Source -C $RepositoryPath show "${Revision}:$gitPath" 2>$null
            if ($LASTEXITCODE -ne 0)
            {
                $issues.Add("Required script '$($scriptAndParameter.Path)' is missing from '$Revision'.")
                continue
            }
            $scriptContent = $scriptContent -join [Environment]::NewLine
        }
        elseif (Test-Path -LiteralPath $scriptPath -PathType Leaf)
        {
            $scriptContent = Get-Content -LiteralPath $scriptPath -Raw
        }
        else
        {
            $issues.Add("Required script '$($scriptAndParameter.Path)' is missing.")
            continue
        }

        $tokens = $null
        $parseErrors = $null
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseInput(
            $scriptContent,
            [ref]$tokens,
            [ref]$parseErrors
        )
        if ($parseErrors)
        {
            $parseDetails = ($parseErrors | ForEach-Object {
                    "line $($_.Extent.StartLineNumber): $($_.Message)"
                }) -join '; '
            $issues.Add("Provisioning script '$($scriptAndParameter.Path)' has PowerShell parse errors: $parseDetails")
            continue
        }

        if ($scriptAndParameter.Parameter)
        {
            $parameterNames = @($scriptAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            if ($scriptAndParameter.Parameter -notin $parameterNames)
            {
                $issues.Add("Provisioning script '$($scriptAndParameter.Path)' is outdated and does not declare parameter '$($scriptAndParameter.Parameter)'.")
            }
        }
        if ($scriptAndParameter.RequiredPattern -and $scriptContent -notmatch $scriptAndParameter.RequiredPattern)
        {
            $issues.Add("Provisioning script '$($scriptAndParameter.Path)' is outdated and does not implement the required secret-backend support.")
        }
    }

    $requiredBuildFiles = @(
        @{
            Path        = 'build.yaml'
            Pattern     = '(?ms)^\s+azureinit:\s*\r?\n\s+- test7\s*\r?\n\s+- LoadDatumConfigData\s*\r?\n\s+- ConfigDataPreparation\b'
            Description = "Azure initialization workflow 'azureinit'"
        }
        @{
            Path        = 'build.ps1'
            Pattern     = '(?s)(?=.*Invoke-Build\s+@PSBoundParameters\s+-Task\s+\$Tasks\s+-File\s+\$MyInvocation\.MyCommand\.Path\s+-Result\s+\$buildResult)(?=.*\$buildResult\.Value\.Error)'
            Description = 'Invoke-Build failure propagation'
        }
    )
    $requiredBuildFiles += @{
        Path        = 'pipelines\build.yml'
        Pattern     = '(?m)^parameters:'
        Description = 'Shared pipeline parameters'
    }
    foreach ($buildFile in $requiredBuildFiles)
    {
        $buildFilePath = Join-Path -Path $RepositoryPath -ChildPath $buildFile.Path
        if ($Revision)
        {
            $gitPath = $buildFile.Path -replace '\\', '/'
            $buildFileContent = & $script:GitCommand.Source -C $RepositoryPath show "${Revision}:$gitPath" 2>$null
            if ($LASTEXITCODE -ne 0)
            {
                $issues.Add("Required file '$($buildFile.Path)' is missing from '$Revision'.")
                continue
            }
            $buildFileContent = $buildFileContent -join [Environment]::NewLine
        }
        elseif (Test-Path -LiteralPath $buildFilePath -PathType Leaf)
        {
            $buildFileContent = Get-Content -LiteralPath $buildFilePath -Raw
        }
        else
        {
            $issues.Add("Required file '$($buildFile.Path)' is missing.")
            continue
        }

        if ($buildFileContent -notmatch $buildFile.Pattern)
        {
            $issues.Add("Required file '$($buildFile.Path)' does not contain the $($buildFile.Description).")
        }
    }

    return $issues.ToArray()
}

function Confirm-AzureDevOpsCloneRefresh
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$Upstream,

        [Parameter(Mandatory)]
        [int]$Behind,

        [Parameter(Mandatory)]
        [int]$Ahead
    )

    $approval = Read-M365DscValidatedInput -Prompt "Local clone is $Behind commit(s) behind and $Ahead commit(s) ahead of '$Upstream'. Refresh it from the latest Azure DevOps version? Tracked local changes and commits will be overwritten except source/Global/ProjectSettings.yml and source/Global/Azure.yml, which are preserved. Untracked files will remain. [y/N]" `
        -Rules 'Enter y/yes to approve or n/no to decline. Enter declines.' -DefaultValue 'n' `
        -Validate { param($Value) if ($Value -notin 'y','yes','n','no') { 'Choose y/yes or n/no.' } }
    return $approval -match '^(?i:y|yes)$'
}

function Update-OutdatedAzureDevOpsClone
{
    [CmdletBinding()]
    param
    (
        [Parameter(Mandatory)]
        [string]$RepositoryPath,

        [Parameter(Mandatory)]
        [string]$AuthorizationHeader,

        [Parameter()]
        [string]$BackupRoot = (Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Microsoft365DscWorkshop\AzureLabBootstrap\CloneBackups')
    )

    $upstream = & $script:GitCommand.Source -C $RepositoryPath rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$upstream))
    {
        throw "The local clone at '$RepositoryPath' has no upstream tracking branch; it cannot be refreshed automatically."
    }

    Set-GitAuthorizationHeader -AuthorizationHeader $AuthorizationHeader
    try
    {
        & $script:GitCommand.Source -C $RepositoryPath fetch --prune origin
        if ($LASTEXITCODE -ne 0)
        {
            throw "Could not fetch the latest Azure DevOps branch '$upstream'."
        }
    }
    finally
    {
        Restore-GitAuthorizationHeader
    }

    $behind = 0
    $behindText = & $script:GitCommand.Source -C $RepositoryPath rev-list --count "HEAD..$upstream"
    if ($LASTEXITCODE -ne 0 -or -not [int]::TryParse([string]$behindText, [ref]$behind))
    {
        throw "Could not determine whether the local clone is behind '$upstream'."
    }

    $ahead = 0
    $aheadText = & $script:GitCommand.Source -C $RepositoryPath rev-list --count "$upstream..HEAD"
    if ($LASTEXITCODE -ne 0 -or -not [int]::TryParse([string]$aheadText, [ref]$ahead))
    {
        throw "Could not determine whether the local clone has commits ahead of '$upstream'."
    }

    if ($behind -eq 0)
    {
        throw "The required Azure scripts are outdated, but the local clone is not behind '$upstream'. Verify the Azure DevOps repository and branch before retrying."
    }

    $remoteIssues = @(Get-ImportedAzureScriptIssues -RepositoryPath $RepositoryPath -Revision $upstream)
    if ($remoteIssues.Count -gt 0)
    {
        throw "The latest Azure DevOps version at '$upstream' does not contain compatible Azure scripts: $($remoteIssues -join ' ')"
    }

    if (-not (Confirm-AzureDevOpsCloneRefresh -Upstream $upstream -Behind $behind -Ahead $ahead))
    {
        throw "The local clone was not changed. Approve the refresh when prompted or configure a new empty LocalPath."
    }

    $backupDirectory = Join-Path -Path $BackupRoot -ChildPath ([guid]::NewGuid().ToString('N'))
    $configurationBackups = [System.Collections.Generic.List[object]]::new()
    $configurationPaths = @(
        'source\Global\ProjectSettings.yml'
        'source\Global\Azure.yml'
    )

    try
    {
        foreach ($relativePath in $configurationPaths)
        {
            $configurationPath = Join-Path -Path $RepositoryPath -ChildPath $relativePath
            if (Test-Path -LiteralPath $configurationPath -PathType Leaf)
            {
                $backupPath = Join-Path -Path $backupDirectory -ChildPath $relativePath
                $backupParent = Split-Path -Path $backupPath -Parent
                $null = New-Item -ItemType Directory -Path $backupParent -Force
                Copy-Item -LiteralPath $configurationPath -Destination $backupPath -Force
                $configurationBackups.Add(@{
                        Path       = $configurationPath
                        BackupPath = $backupPath
                    })
            }
        }
    }
    catch
    {
        if (Test-Path -LiteralPath $backupDirectory)
        {
            Remove-Item -LiteralPath $backupDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }

        throw "Could not safely back up local configuration before refreshing the clone: $($_.Exception.Message)"
    }

    $refreshError = $null
    try
    {
        & $script:GitCommand.Source -C $RepositoryPath reset --hard $upstream
        if ($LASTEXITCODE -ne 0)
        {
            throw "Git reset to '$upstream' failed with exit code $LASTEXITCODE."
        }
    }
    catch
    {
        $refreshError = $_.Exception.Message
    }

    $restoreErrors = [System.Collections.Generic.List[string]]::new()
    foreach ($configurationBackup in $configurationBackups)
    {
        try
        {
            Copy-Item -LiteralPath $configurationBackup.BackupPath -Destination $configurationBackup.Path -Force
        }
        catch
        {
            $restoreErrors.Add("$($configurationBackup.Path): $($_.Exception.Message)")
        }
    }

    if ($restoreErrors.Count -gt 0)
    {
        throw "Could not restore local configuration after refreshing the clone. Backups were retained at '$backupDirectory'. $($restoreErrors -join '; ')"
    }

    if ($refreshError)
    {
        Remove-Item -LiteralPath $backupDirectory -Recurse -Force -ErrorAction SilentlyContinue
        throw "Could not refresh the local clone: $refreshError"
    }

    if (Test-Path -LiteralPath $backupDirectory)
    {
        try
        {
            Remove-Item -LiteralPath $backupDirectory -Recurse -Force -ErrorAction Stop
        }
        catch
        {
            Write-Warning "The clone was refreshed, but temporary configuration backups could not be removed from '$backupDirectory': $($_.Exception.Message)"
        }
    }

    Write-Host "Refreshed local Azure DevOps clone to '$upstream'; local configuration files were preserved." -ForegroundColor Green
}

function Invoke-LabScript
{
    param
    (
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter()]
        [hashtable]$Arguments = @{}
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf))
    {
        throw "Required lab script '$Path' was not found."
    }

    Write-Host "Running file: '$Path'." -ForegroundColor Yellow
    try
    {
        & $Path @Arguments
        Write-Host "Completed file: '$Path'." -ForegroundColor Green
    }
    catch
    {
        Write-Host "Failed file: '$Path'." -ForegroundColor Red
        throw
    }
}

function Invoke-LabScriptWithGitAuthorization
{
    param
    (
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter()]
        [hashtable]$Arguments = @{}
    )

    Set-GitAuthorizationHeader -AuthorizationHeader $script:GitAuthorizationHeader
    try
    {
        Invoke-LabScript -Path $Path -Arguments $Arguments
    }
    finally
    {
        Restore-GitAuthorizationHeader
    }
}

function Get-EnvironmentNames
{
    param
    (
        [Parameter(Mandatory)]
        [object]$Datum
    )

    $environments = @($Datum.Global.Azure.Environments.Keys)
    if ($environments.Count -eq 0)
    {
        throw "Configure at least one environment in 'source/Global/Azure.yml'."
    }

    foreach ($environmentName in $environments)
    {
        $environment = $Datum.Global.Azure.Environments[$environmentName]
        foreach ($field in @('AzTenantName'))
        {
            if ([string]::IsNullOrWhiteSpace([string]$environment.$field) -or [string]$environment.$field -match '^<.+>$')
            {
                throw "Set 'Environments.$environmentName.$field' in 'source/Global/Azure.yml'; tenant and subscription IDs are discovered at sign-in and stored in KDBX."
            }
        }

        foreach ($field in @('HasExchangeOnline', 'HasSharePointOnline'))
        {
            if ($null -eq $environment.$field -or $environment.$field -isnot [bool])
            {
                throw "'Environments.$environmentName.$field' in 'source/Global/Azure.yml' must be true or false."
            }
        }

        Write-Host ("[Environment: {0}] Configured tenant: {1} | Exchange Online: {2} | SharePoint Online: {3}" -f
            $environmentName, $environment.AzTenantName, $environment.HasExchangeOnline, $environment.HasSharePointOnline) -ForegroundColor Cyan

    }

    return $environments
}

function Assert-BuildAgentPassword
{
    param
    (
        [Parameter(Mandatory)]
        [securestring]$Password
    )

    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)
    try
    {
        $plainPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        $characterClassCount = @(
            [bool]($plainPassword -cmatch '[A-Z]')
            [bool]($plainPassword -cmatch '[a-z]')
            [bool]($plainPassword -match '\d')
            [bool]($plainPassword -match '[^A-Za-z0-9]')
        ).Where({ $_ }).Count
        if ($plainPassword.Length -lt 12 -or $characterClassCount -lt 3)
        {
            throw 'BuildAgents.Password must be at least 12 characters and include at least three of uppercase, lowercase, numeric, and special characters.'
        }
    }
    finally
    {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
    }
}

function Remove-StaleMicrosoft365DscVersions
{
    param
    (
        [Parameter(Mandatory)]
        [string]$RepositoryRoot
    )

    $moduleSpecification = Import-PowerShellDataFile -LiteralPath (Join-Path -Path $RepositoryRoot -ChildPath 'RequiredModules.psd1')
    $pinnedVersion = [string]$moduleSpecification.Microsoft365DSC
    $modulePath = Join-Path -Path $RepositoryRoot -ChildPath 'output\RequiredModules\Microsoft365DSC'
    if (-not (Test-Path -LiteralPath $modulePath))
    {
        return
    }

    $loadedFromPath = Get-Module -Name Microsoft365DSC |
        Where-Object { $_.ModuleBase.StartsWith($modulePath, [StringComparison]::OrdinalIgnoreCase) }
    if ($loadedFromPath)
    {
        throw "Microsoft365DSC is already loaded from '$modulePath'. Close this PowerShell session and retry."
    }

    Get-ChildItem -LiteralPath $modulePath -Directory |
        Where-Object Name -NE $pinnedVersion |
        Remove-Item -Recurse -Force -ErrorAction Stop
}

function Get-PipelineRepositoryIssues
{
    param(
        [Parameter(Mandatory)][string]$RepositoryPath,
        [Parameter(Mandatory)][ValidateSet('Kdbx')][string]$Backend,
        [string]$SourceRoot = $repositoryRoot
    )
    $contract = Get-M365DscWorkloadContract -RepositoryRoot $RepositoryPath
    if (-not (Test-M365DscWorkloadCustomization -SourceRoot $SourceRoot))
    {
        $pipelinePaths = @('build', 'deltaReport', 'export', 'push', 'reapply', 'test') |
            ForEach-Object { Get-M365DscWorkloadPipelinePath -Contract $contract -Name $_ }
        if (-not @($pipelinePaths | Where-Object {
            Test-Path -LiteralPath (Join-Path $RepositoryPath $_.Replace('/', '\')) -PathType Leaf
        }).Count)
        {
            "No supported upstream pipeline YAML was found in '$RepositoryPath'. Configuration-only publication never supplies missing workflow files."
        }
        return
    }
    $delivery = 'AzureDevOps'
    if ($delivery -notin $contract.CredentialDelivery)
    {
        "Workload contract does not support credential delivery '$delivery'."
    }
    if ($contract.IsLegacy) { Get-M365DscPipelineCredentialAssetIssues -SourceRoot $SourceRoot }
    else { Get-M365DscPipelineCredentialAssetIssues -SourceRoot $RepositoryPath }
    $paths = @('build', 'deltaReport', 'export', 'push', 'reapply', 'test') |
        ForEach-Object { "pipelines\$_.yml" }
    $paths += 'build.ps1', 'build.yaml', 'RequiredModules.psd1', 'source\Datum.yml'
    foreach ($relativePath in $paths)
    {
        if ($contract.IsLegacy -and $relativePath -eq 'pipelines\deltaReport.yml' -and
            (Test-Path -LiteralPath (Join-Path $SourceRoot $relativePath) -PathType Leaf))
        {
            continue
        }
        if (-not (Test-Path -LiteralPath (Join-Path $contract.Root $relativePath) -PathType Leaf))
        {
            "Required pipeline input '$relativePath' is missing from '$RepositoryPath'."
        }
    }
}

function Sync-PipelineRepositoryConfiguration
{
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string]$TargetRoot
    )
    if (-not (Test-M365DscWorkloadCustomization -SourceRoot $SourceRoot))
    {
        Assert-M365DscWorkloadCodeUnmodified -RepositoryRoot $TargetRoot
    }
    Sync-M365DscPipelinePublicConfiguration -SourceRoot $SourceRoot -TargetRoot $TargetRoot -IncludeMetadata
}

if ($PSVersionTable.PSVersion -lt [version]'7.6.10')
{
    throw 'PowerShell 7.6.10 or later is required. Start the script from pwsh, not Windows PowerShell.'
}
if (-not $IsWindows)
{
    throw 'The Azure lab bootstrap supports Windows only.'
}

$windowsIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$windowsPrincipal = [Security.Principal.WindowsPrincipal]::new($windowsIdentity)
if (-not $windowsPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))
{
    throw 'Run bootstrap from an elevated PowerShell 7 session; the Azure preparation script installs machine-wide modules.'
}

Assert-FreshAzureSession

$script:GitCommand = Get-Command -Name git -ErrorAction SilentlyContinue
if (-not $script:GitCommand)
{
    throw 'Git is required but was not found on PATH.'
}

$repositoryRoot = (& $script:GitCommand.Source -C $PSScriptRoot rev-parse --show-toplevel 2>$null)
if ($LASTEXITCODE -ne 0 -or -not $repositoryRoot)
{
    throw 'Run this script from a checkout of the Microsoft365DscWorkshop repository.'
}
$repositoryRoot = (Resolve-Path -LiteralPath $repositoryRoot).Path
$sourceSettingsPath = Join-Path -Path $repositoryRoot -ChildPath 'source\Global\ProjectSettings.yml'
$sourceAzurePath = Join-Path -Path $repositoryRoot -ChildPath 'source\Global\Azure.yml'
if (-not (Test-Path -LiteralPath $sourceSettingsPath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $sourceAzurePath -PathType Leaf))
{
    throw 'Both source/Global/ProjectSettings.yml and source/Global/Azure.yml are required.'
}

Import-Module (Join-Path $repositoryRoot 'lab\Secrets\SecretBackend.psm1') -ErrorAction Stop

$script:pwshCommand = Get-Command -Name pwsh -ErrorAction SilentlyContinue
if (-not $pwshCommand)
{
    throw 'PowerShell 7 (pwsh) is required to restore the repository dependencies in an isolated process.'
}

Remove-StaleMicrosoft365DscVersions -RepositoryRoot $repositoryRoot
$sourceRequiredModules = Join-Path -Path $repositoryRoot -ChildPath 'output\RequiredModules'
if ($env:PSModulePath -notlike "*$sourceRequiredModules*")
{
    $env:PSModulePath = "$sourceRequiredModules;$env:PSModulePath"
}

Write-BootstrapPhase -Index 1 -Description 'Restore dependencies for the [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper)'
$script:phaseStatus = 'Failed'
try
{
    . {
        $dependenciesAvailable = Test-SourceDependencyRestoreComplete `
            -RepositoryRoot $repositoryRoot `
            -RequiredModulesPath $sourceRequiredModules `
            -ForceRestore:$ForceDependencyRestore

        if ($dependenciesAvailable)
        {
            Write-Host ('Skipping phase 01/{0:D2}: all required dependency versions are already installed.' -f $script:BootstrapPhaseCount) -ForegroundColor DarkGray
            $script:phaseStatus = 'Skipped'
        }
        else
        {
            $yamlModuleRoot = Join-Path -Path $sourceRequiredModules -ChildPath 'powershell-yaml'
            $yamlModuleManifest = Get-ChildItem -LiteralPath $yamlModuleRoot -Filter 'powershell-yaml.psd1' -File -Recurse -ErrorAction SilentlyContinue |
                Select-Object -First 1
                $dependencyRestoreArguments = @('-UsePSResourceGet')
                if (-not $yamlModuleManifest)
                {
                    $dependencyRestoreArguments += '-WithYAML'
                }
                else
                {
                    $dependencyRestoreArguments += '-WithYAML:$false'
                    Write-Host "Using existing PowerShell-Yaml module at '$($yamlModuleManifest.FullName)'; it is excluded as a direct restore target, but another package may still request it as a transitive dependency." -ForegroundColor Yellow
                }

                $sourceDependencyScript = Join-Path -Path $repositoryRoot -ChildPath 'Resolve-Dependency.ps1'
                Write-Host "Running file: '$sourceDependencyScript' $($dependencyRestoreArguments -join ' ')."
                Invoke-BootstrapChildScript -Path $sourceDependencyScript -Arguments @{
                    UsePSResourceGet = $true
                    WithYAML = (-not $yamlModuleManifest)
                }
                if ($LASTEXITCODE -ne 0)
                {
                    throw "Source dependency restore failed with exit code $LASTEXITCODE."
                }
                Write-Host 'Completed [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) dependency restore.' -ForegroundColor Green
                $script:phaseStatus = 'Completed'
            }
        } *>&1 | Write-M365DscBootstrapOutput -LogPath $script:BootstrapLogPath
}
catch
{
    $script:BootstrapPhaseFailureMessage = $_.Exception.Message
    $cancelled = Test-M365DscInputCancellation -ErrorRecord $_
    if ($cancelled)
    {
        $phaseStatus = 'Cancelled'
        Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message 'Input cancelled by the operator.' -Level Phase
    }
    else { Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message "$($_ | Out-String)`n$($_.Exception)`n$($_.ScriptStackTrace)" -Level Error }
    if ($cancelled) { return }
    throw
}
finally
{
    Complete-BootstrapPhase -Status $phaseStatus
}

Write-BootstrapPhase -Index 2 -Description 'Read and validate project and tenant configuration'
$phaseStatus = 'Failed'
try
{
        . {
            Import-Module -Name Datum -ErrorAction Stop
            Import-Module -Name Datum.ProtectedData -ErrorAction Stop

            $sourceDatum = New-DatumStructure -DefinitionFile (Join-Path -Path $repositoryRoot -ChildPath 'source\Datum.yml')
            Import-Module (Join-Path $repositoryRoot 'lab\Secrets\SecretBackend.psm1') -ErrorAction Stop
            $env:M365DSC_SECRET_BACKEND = $SecretBackend
            Set-M365DscSecretBackendSetting -Path $sourceSettingsPath -Backend $SecretBackend
            if ($SecretStorePath) { $env:M365DSC_SECRET_STORE = $SecretStorePath }
            Invoke-LabScript -Path (Join-Path $repositoryRoot 'lab\Azure\04 Setup Project Settings KDBX.ps1') `
                -Arguments @{ RetainPasswordForSession = $true }
            Import-Module (Join-Path $repositoryRoot 'lab\Secrets\Kdbx\Store.psm1') -ErrorAction Stop
            $script:ProtectedKdbxPassword = Get-M365DscKdbxProtectedPassword
            $sourceDatum = New-DatumStructure -DefinitionFile (Join-Path -Path $repositoryRoot -ChildPath 'source\Datum.yml')
            $sourceDatum = Get-M365DscProjectConfiguration -Datum $sourceDatum
            $sourceProjectSettings = $sourceDatum.Global.ProjectSettings
            $customizeWorkload = Test-M365DscWorkloadCustomization -SourceRoot $repositoryRoot
            Write-Host "Workload customization: $customizeWorkload (configuration values are always filled; false preserves upstream code and workflows)." -ForegroundColor Cyan
            $script:OrganizationName = [string](Get-RequiredConfigurationValue -Configuration $sourceProjectSettings -Name 'OrganizationName' -Path 'source/Global/ProjectSettings.yml: OrganizationName')
            $script:ProjectName = [string](Get-RequiredConfigurationValue -Configuration $sourceProjectSettings -Name 'ProjectName' -Path 'source/Global/ProjectSettings.yml: ProjectName')
            $script:RepositoryName = [string](Get-RequiredConfigurationValue -Configuration $sourceProjectSettings -Name 'RepositoryName' -Path 'source/Global/ProjectSettings.yml: RepositoryName')
            $localPathValue = [string](Get-RequiredConfigurationValue -Configuration $sourceProjectSettings -Name 'LocalPath' -Path 'source/Global/ProjectSettings.yml: LocalPath')
            $null = Get-RequiredConfigurationValue -Configuration $sourceProjectSettings -Name 'AgentPoolName' -Path 'source/Global/ProjectSettings.yml: AgentPoolName'
            $buildAgentUserName = [string](Get-RequiredConfigurationValue -Configuration $sourceProjectSettings.BuildAgents -Name 'UserName' -Path 'source/Global/ProjectSettings.yml: BuildAgents.UserName')
            $null = Get-RequiredConfigurationValue -Configuration $sourceProjectSettings.BuildAgents -Name 'AzureLocation' -Path 'source/Global/ProjectSettings.yml: BuildAgents.AzureLocation'
            $buildAgentVmSize = [string](Get-RequiredConfigurationValue -Configuration $sourceProjectSettings.BuildAgents -Name 'AzureRoleSize' -Path 'source/Global/ProjectSettings.yml: BuildAgents.AzureRoleSize')

            if ($script:OrganizationName -notmatch '^[A-Za-z0-9._-]+$')
            {
                throw "Invalid OrganizationName in 'source/Global/ProjectSettings.yml'."
            }
            if ($script:ProjectName -notmatch '^[A-Za-z0-9._ -]+$' -or
                $script:RepositoryName -notmatch '^[A-Za-z0-9._ -]+$')
            {
                throw 'ProjectName and RepositoryName in ProjectSettings.yml may contain only letters, digits, spaces, periods, underscores, and hyphens.'
            }
            if ($buildAgentUserName -notmatch '^[A-Za-z0-9._-]+$' -or $buildAgentVmSize -notmatch '^[A-Za-z0-9_]+$')
            {
                throw 'BuildAgents.UserName or BuildAgents.AzureRoleSize in ProjectSettings.yml contains unsupported characters.'
            }
            $resolvedLocalPath = [IO.Path]::GetFullPath($localPathValue)
            $repositoryPrefix = $repositoryRoot.TrimEnd('\') + '\'
            if ($resolvedLocalPath.Equals($repositoryRoot, [StringComparison]::OrdinalIgnoreCase) -or
                $resolvedLocalPath.StartsWith($repositoryPrefix, [StringComparison]::OrdinalIgnoreCase))
            {
                throw 'LocalPath must place the workload checkout outside the [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper).'
            }

            $script:EnvironmentNames = @(Get-EnvironmentNames -Datum $sourceDatum)
            $resumeIdentity = [ordered]@{
                SecretBackend        = $SecretBackend
                SecretStoreIdentity  = Get-M365DscDeploymentId
                RepositoryRoot       = $repositoryRoot
                OrganizationName     = $script:OrganizationName
                ProjectName          = $script:ProjectName
                RepositoryName       = $script:RepositoryName
                GitHubRepositoryUrl  = [string]$sourceProjectSettings.GitHubRepositoryUrl
                LocalPath            = $resolvedLocalPath
                AgentPoolName        = [string]$sourceProjectSettings.AgentPoolName
                NumberOfBuildAgents  = [string]$sourceProjectSettings.NumbertOfBuildAgents
                GitUserName          = [string]$sourceProjectSettings.GitUserName
                GitUserEmail         = [string]$sourceProjectSettings.GitUserEmail
                BuildAgentUserName   = [string]$sourceProjectSettings.BuildAgents.UserName
                BuildAgentLocation   = [string]$sourceProjectSettings.BuildAgents.AzureLocation
                BuildAgentVmSize     = [string]$sourceProjectSettings.BuildAgents.AzureRoleSize
                Environments         = @(
                    foreach ($environmentName in ($script:EnvironmentNames | Sort-Object))
                    {
                        $environment = $sourceDatum.Global.Azure.Environments[$environmentName]
                        [ordered]@{
                            Name                = $environmentName
                            TenantName          = [string]$environment.AzTenantName
                            HasExchangeOnline   = [string]$environment.HasExchangeOnline
                            HasSharePointOnline = [string]$environment.HasSharePointOnline
                        }
                    }
                )
            }
            $identityHash = Get-BootstrapIdentityHash -Identity $resumeIdentity
            $script:BootstrapIdentityNames = @{}
            foreach ($environmentName in $script:EnvironmentNames)
            {
                $script:BootstrapIdentityNames[$environmentName] = @(
                    $sourceDatum.Global.Azure.Environments[$environmentName].Identities |
                        ForEach-Object { [string]$_.Name } | Sort-Object
                )
            }
            $configurationHashes = Get-M365DscBootstrapConfigurationHashes -Identity $resumeIdentity -IdentityNames $script:BootstrapIdentityNames
            $script:BootstrapCheckpointStoreDirectory = Join-Path $env:LOCALAPPDATA 'Microsoft365DscWorkshop\AzureLabBootstrap'
            $allowedStages = @(
                'bootstrap-project-settings'
                'import-repository'
                'verify-import'
                'prepare-machine'
                'restore-target-dependencies'
                'initialize-target-build'
                'register-applications'
                'test-connections'
                'configure-devops'
                'create-vms'
                'configure-agents'
            )

            $plan = Get-M365DscBootstrapCheckpointPlan -Identity $resumeIdentity -LegacyFingerprint $identityHash `
                -RepositoryRoot $repositoryRoot -CheckpointDirectory $script:BootstrapCheckpointStoreDirectory -Restart:$Restart
            $script:BootstrapCheckpointLease = $plan.Lease
            $script:BootstrapCheckpointPath = $plan.Path
            $script:BootstrapCheckpoint = $plan.Checkpoint
            $script:BootstrapLegacyCheckpointPath = $plan.LegacyPath
            try
            {
                $checkpointMigrated = Update-BootstrapCheckpointSchema -Checkpoint $script:BootstrapCheckpoint
                $savedStages = @($script:BootstrapCheckpoint.CompletedStages)
                if (@($savedStages | Where-Object { $_ -notin $allowedStages }).Count -gt 0 -or
                    ($script:BootstrapCheckpoint.CurrentStage -and $script:BootstrapCheckpoint.CurrentStage -notin $allowedStages))
                {
                    throw 'The checkpoint contains unknown stages.'
                }
                $script:BootstrapCheckpoint.CompletedStages = $savedStages
                $invalidateUnknown = -not $script:BootstrapCheckpoint['ConfigurationHashes'] -and
                    $script:BootstrapCheckpoint.Fingerprint -ne $identityHash
                $invalidated = @(Update-M365DscBootstrapCheckpointConfiguration -Checkpoint $script:BootstrapCheckpoint `
                    -ConfigurationHashes $configurationHashes -InvalidateUnknown:$invalidateUnknown)
                $script:BootstrapCheckpoint.Fingerprint = $identityHash
                Save-BootstrapCheckpoint
                if ($checkpointMigrated)
                {
                    Write-Host 'Updated the saved checkpoint schema; workload checkout setup will be rechecked.' -ForegroundColor Yellow
                }
                if ($invalidated.Count)
                {
                    Write-Host "Configuration changed. Rechecking: $($invalidated -join ', '). Other completed phases are retained." -ForegroundColor Yellow
                }
                Write-Host "Current deployment checkpoint: $script:BootstrapCheckpointPath" -ForegroundColor DarkGray
                if ($script:BootstrapCheckpoint.CurrentStage)
                {
                    Write-Host "Resuming by retrying the previously interrupted stage '$($script:BootstrapCheckpoint.CurrentStage)'." -ForegroundColor Yellow
                }
            }
            catch
            {
                throw "Could not initialize the current Azure lab checkpoint '$script:BootstrapCheckpointPath'. Use -Restart to archive it and start over. $($_.Exception.Message)"
            }
                $sourceDatum = $null
            } *>&1 | Write-M365DscBootstrapOutput -LogPath $script:BootstrapLogPath
    $sourceProjectSettings = $null
    $phaseStatus = 'Completed'
}
catch
{
    $script:BootstrapPhaseFailureMessage = $_.Exception.Message
    $cancelled = Test-M365DscInputCancellation -ErrorRecord $_
    if ($cancelled)
    {
        $phaseStatus = 'Cancelled'
        Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message 'Input cancelled by the operator.' -Level Phase
    }
    else { Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message "$($_ | Out-String)`n$($_.Exception)`n$($_.ScriptStackTrace)" -Level Error }
    if ($script:BootstrapCheckpointLease) { $script:BootstrapCheckpointLease.Dispose(); $script:BootstrapCheckpointLease = $null }
    if (Get-Command Close-M365DscSecretStore -ErrorAction SilentlyContinue) { Close-M365DscSecretStore }
    $env:M365DSC_SECRET_BACKEND = $previousSecretBackend
    if ($cancelled) { return }
    throw
}
finally
{
    Complete-BootstrapPhase -Status $phaseStatus
}

try
{
    Invoke-BootstrapStage -Index 3 -Name 'bootstrap-project-settings' `
        -Description 'Prepare project credential storage' `
        -Action {
            Write-Host 'Using the unlocked KDBX operator database.'
        }

    $script:BootstrapCheckpoint.CompletedStages = @($script:BootstrapCheckpoint.CompletedStages | Where-Object {
            $_ -notin @('import-repository', 'verify-import', 'restore-target-dependencies')
        })
    Save-BootstrapCheckpoint
    Invoke-BootstrapStage -Index 4 -Name 'import-repository' `
        -Description 'Select the GitHub pipeline branch and synchronize the configured local checkouts' `
        -Action {
            $repositoryImportScript = Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\05 Import GitHub Repository.ps1'
            Invoke-LabScript -Path $repositoryImportScript -Arguments @{}
            Import-Module PowerShell-Yaml -ErrorAction Stop
            $recoverySettings = Get-Content -LiteralPath $sourceSettingsPath -Raw -ErrorAction Stop | ConvertFrom-Yaml
            $projectChanged = [string]$recoverySettings.ProjectName -ne $script:ProjectName
            if (Update-BootstrapProjectRecoveryCheckpoint -Settings $recoverySettings -Identity $resumeIdentity)
            {
                if ($projectChanged) { $script:BootstrapCheckpoint.CompletedStages = @('bootstrap-project-settings') }
                Save-BootstrapCheckpoint
            }
        }

    $selectedPipelineBranch = & $script:GitCommand.Source -C $resolvedLocalPath symbolic-ref --short HEAD
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$selectedPipelineBranch))
    {
        throw 'Could not read the selected workload checkout branch.'
    }
    Update-BootstrapPipelineBranchCheckpoint -Branch $selectedPipelineBranch

    $developmentCommit = & $script:GitCommand.Source -C $repositoryRoot rev-parse HEAD
    if ($LASTEXITCODE -ne 0)
    {
        throw 'Could not read the [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) repository commit.'
    }
    $developmentDiff = & $script:GitCommand.Source -C $repositoryRoot diff --no-ext-diff HEAD -- lab build.ps1 build.yaml RequiredModules.psd1 Resolve-Dependency.ps1 Resolve-Dependency.psd1
    if ($LASTEXITCODE -ne 0)
    {
        throw 'Could not inspect uncommitted development provisioning changes.'
    }
    $developmentRevision = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
            [Text.Encoding]::UTF8.GetBytes("$developmentCommit`n$($developmentDiff -join "`n")")
        )).ToLowerInvariant()
    Update-BootstrapRepositoryCheckpoint -Commit $developmentRevision

    Push-Location -LiteralPath $repositoryRoot
    try
    {
        Invoke-BootstrapStage -Index 5 -Name 'verify-import' `
            -Description 'Verify pipeline inputs and shared credential assets' `
            -Action {
                $pipelineIssues = @(Get-PipelineRepositoryIssues -RepositoryPath $resolvedLocalPath -Backend $SecretBackend -SourceRoot $repositoryRoot)
                if ($pipelineIssues.Count -gt 0)
                {
                    throw "Pipeline inputs are incomplete: $($pipelineIssues -join ' ')"
                }
            }

                $pipelineContract = Get-M365DscWorkloadContract -RepositoryRoot $resolvedLocalPath
                $artifactPaths = @(
                    if ($customizeWorkload -and $pipelineContract.IsLegacy) { Get-M365DscPipelineCredentialAssetPaths }
                    'lab\Azure\WorkloadContract.ps1',
                    'lab\Azure\PipelineCredentials.ps1', 'lab\Azure\PipelineConfiguration.ps1',
                    'lab\Azure\20 Configure AzDo Project.ps1', 'lab\Azure\21 Test Pipeline YAML.ps1',
                    'lab\Secrets\Kdbx\PipelinePublisher.psm1'
                )
        $artifactHashes = foreach ($relativePath in $artifactPaths)
        {
            $hash = (Get-FileHash -LiteralPath (Join-Path $repositoryRoot $relativePath) -Algorithm SHA256 -ErrorAction Stop).Hash
            "$relativePath`:$hash"
        }
        $artifactHashes = @($artifactHashes) + "customize-workload:$customizeWorkload"
        if (-not $pipelineContract.IsLegacy)
        {
            $artifactHashes += 'workload-contract:' + (Get-FileHash -LiteralPath (Join-Path $resolvedLocalPath 'M365Dsc.Workload.json') -Algorithm SHA256 -ErrorAction Stop).Hash
        }
        $artifactRevision = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes($artifactHashes -join "`n")
            )).ToLowerInvariant()


        Invoke-BootstrapStage -Index 6 -Name 'prepare-machine' `
            -Description 'Prepare the Azure lab machine' `
            -Action {
                $preparationScript = Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\00 Prep.ps1'
                Write-Host "Running file in a clean PowerShell process: '$preparationScript'." -ForegroundColor Yellow
                Invoke-BootstrapChildScript -Path $preparationScript -Arguments @{ ProjectName = $script:ProjectName }
                if ($LASTEXITCODE -ne 0)
                {
                    throw "Azure lab machine preparation failed with exit code $LASTEXITCODE."
                }
            }

        Invoke-BootstrapStage -Index 7 -Name 'restore-target-dependencies' -AlwaysRun `
            -Description 'Apply the selected workload publication mode without exposing operator secrets' `
            -Action {
                Sync-PipelineRepositoryConfiguration -SourceRoot $repositoryRoot -TargetRoot $resolvedLocalPath
                $configurationPaths = @(Get-M365DscWorkloadConfigurationPaths -Contract (
                    Get-M365DscWorkloadContract -RepositoryRoot $resolvedLocalPath
                ))
                $configurationChanges = @(& $script:GitCommand.Source -C $resolvedLocalPath status `
                    --porcelain --untracked-files=all -- $configurationPaths)
                if ($LASTEXITCODE -ne 0)
                {
                    throw 'Could not inspect synchronized workload configuration changes.'
                }
                if ($configurationChanges.Count)
                {
                    $script:BootstrapCheckpoint.CompletedStages = @(
                        $script:BootstrapCheckpoint.CompletedStages | Where-Object { $_ -ne 'configure-devops' }
                    )
                    if ($script:BootstrapCheckpoint.StageStates)
                    {
                        $script:BootstrapCheckpoint.StageStates.Remove('configure-devops')
                    }
                    Write-Host 'Public workload configuration has pending changes. Azure DevOps configuration and protected pipeline-secret delivery will be refreshed.' -ForegroundColor Cyan
                }
            }

        Invoke-BootstrapStage -Index 8 -Name 'initialize-target-build' `
            -Description 'Initialize the [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) Azure build' `
            -Action {
                if (-not (Get-M365DscWorkloadContract -RepositoryRoot $resolvedLocalPath).IsLegacy)
                {
                    Write-Host 'Workload contract v1: build initialization belongs to the workload pipelines; no development workload build was executed.'
                    return
                }
                $sourceBuildScript = Join-Path -Path $repositoryRoot -ChildPath 'build.ps1'
                Write-Host "Running file: '$sourceBuildScript' -Tasks azureinit in a clean PowerShell process."
                Invoke-BootstrapChildScript -Path $sourceBuildScript -Arguments @{ Tasks = 'azureinit' }
                if ($LASTEXITCODE -ne 0)
                {
                    throw "The [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) Azure build initialization task failed with exit code $LASTEXITCODE."
                }

                Write-Host 'Completed [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) Azure build initialization.' -ForegroundColor Green
            }

                . {
                    $sourceRequiredModulesFile = Join-Path -Path $repositoryRoot -ChildPath 'RequiredModules.psd1'
                    $sourceRequiredModulesManifest = Import-PowerShellDataFile -LiteralPath $sourceRequiredModulesFile
                    $azComputeRequirement = $sourceRequiredModulesManifest['Az.Compute']
                    $azComputeVersion = if ($azComputeRequirement -is [System.Collections.IDictionary]) {
                        [string]$azComputeRequirement.Version
                    }
                    else {
                        [string]$azComputeRequirement
                    }
                    if ([string]::IsNullOrWhiteSpace($azComputeVersion))
                    {
                        throw "The [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) repository does not pin an Az.Compute version in '$sourceRequiredModulesFile'."
                    }
                    Import-Module -Name Az.Compute -RequiredVersion $azComputeVersion -ErrorAction Stop
                    $provisioningDatum = New-DatumStructure -DefinitionFile (Join-Path -Path $repositoryRoot -ChildPath 'source\Datum.yml')
                    Import-Module -Name (Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\AzHelpers.psm1') -Force -ErrorAction Stop
                    $provisioningDatum = Get-M365DscProjectSecrets -Datum $provisioningDatum
                    $provisioningSettings = $provisioningDatum.Global.ProjectSettings
                    if ([string]$provisioningSettings.OrganizationName -ne $script:OrganizationName -or
                        [string]$provisioningSettings.ProjectName -ne $script:ProjectName -or
                        [string]$provisioningSettings.RepositoryName -ne $script:RepositoryName)
                    {
                        throw 'Development ProjectSettings.yml changed the Azure DevOps organization, project, or repository during setup.'
                    }
                    $script:targetEnvironmentNames = @(Get-EnvironmentNames -Datum $provisioningDatum)
                    $provisioningPat = [string]$provisioningSettings.PersonalAccessToken
                    $provisioningBuildPassword = [string]$provisioningSettings.BuildAgents.Password
                    $script:secureBuildAgentPassword = ConvertTo-SecureStringFromOperatorStore -Value $provisioningBuildPassword
                    Assert-BuildAgentPassword -Password $script:secureBuildAgentPassword
                    $script:GitAuthorizationHeader = "AUTHORIZATION: Basic $([Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$provisioningPat")))"
                    $provisioningSettings.PersonalAccessToken = $null
                    $provisioningSettings.BuildAgents.Password = $null
                    $provisioningPat = $null
                    $provisioningBuildPassword = $null
                    $provisioningDatum = $null
                    $provisioningSettings = $null
                } *>&1 | Write-M365DscBootstrapOutput -LogPath $script:BootstrapLogPath

        Invoke-BootstrapStage -Index 9 -Name 'register-applications' `
            -Description 'Register tenant applications and store credentials' `
            -Action {
                $appRegistrationScript = Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\10 Setup App Registrations.ps1'
                Invoke-LabScript -Path $appRegistrationScript -Arguments @{}
            }

        Invoke-BootstrapStage -Index 10 -Name 'test-connections' `
            -Description 'Test tenant application connections' `
            -Action {
                $connectionTestScript = Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\11 Test Connection.ps1'
                Invoke-LabScript -Path $connectionTestScript -Arguments @{ EnvironmentName = $script:targetEnvironmentNames }
            }

        Update-BootstrapPipelineCredentialCheckpoint -Revision $artifactRevision `
            -SecretStorePath (Resolve-M365DscKdbxPath)

        Invoke-BootstrapStage -Index 11 -Name 'configure-devops' `
            -Description 'Configure Azure DevOps environments, agent pool, and pipelines' `
            -Action {
                $projectSetupScript = Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\20 Configure AzDo Project.ps1'
                Invoke-LabScriptWithGitAuthorization -Path $projectSetupScript -Arguments @{
                    PipelineRepositoryPath = $resolvedLocalPath
                    PipelineBranch = $selectedPipelineBranch
                }
                if ($customizeWorkload)
                {
                    Invoke-LabScript -Path (Join-Path $repositoryRoot 'lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1') `
                        -Arguments @{ EnvironmentName = $script:targetEnvironmentNames }
                    Invoke-LabScript -Path (Join-Path $repositoryRoot 'lab\Azure\21 Test Pipeline YAML.ps1') `
                        -Arguments @{ PipelineBranch = $selectedPipelineBranch; EnvironmentName = $script:targetEnvironmentNames }
                }
                else
                {
                    Write-Host 'Configuration-only publication: no adapted worker credential delivery or YAML preview. Configure the native credentials required by the unchanged upstream workflows.' -ForegroundColor Yellow
                }
            }

        Invoke-BootstrapStage -Index 12 -Name 'create-vms' `
            -Description 'Install Bicep if needed and create worker VMs' `
            -Action {
                Add-BicepInstallDirectoriesToPath
                $bicepCommand = Get-Command -Name bicep -ErrorAction SilentlyContinue
                if (-not $bicepCommand)
                {
                    $wingetCommand = Get-Command -Name winget -ErrorAction SilentlyContinue
                    $wingetExitCode = 0
                    if ($wingetCommand)
                    {
                        Write-Host 'Installing the Bicep CLI with winget.'
                        Write-Host "Running command: '$($wingetCommand.Source) install --exact --id Microsoft.Bicep'."
                        & $wingetCommand.Source install --exact --id Microsoft.Bicep --source winget --accept-source-agreements --accept-package-agreements --disable-interactivity
                        $wingetExitCode = $LASTEXITCODE
                    }
                    else
                    {
                        Install-BicepCliFromRelease
                    }

                    Add-BicepInstallDirectoriesToPath
                    $bicepCommand = Get-Command -Name bicep -ErrorAction SilentlyContinue
                    if (-not $bicepCommand)
                    {
                        if ($wingetExitCode -ne 0)
                        {
                            throw "Bicep CLI installation failed with exit code $wingetExitCode and no executable was found."
                        }

                        throw 'Bicep installation completed but the CLI was not found. Open a new PowerShell session or install Bicep to a directory on PATH.'
                    }

                    if ($wingetExitCode -ne 0)
                    {
                        Write-Warning "Winget returned exit code $wingetExitCode, but the existing Bicep CLI is available at '$($bicepCommand.Source)'. Continuing."
                    }
                }

                Write-Host "Using Bicep CLI at '$($bicepCommand.Source)'."
                & $bicepCommand.Source --version
                $bicepVersionExitCode = $LASTEXITCODE
                if ($bicepVersionExitCode -ne 0)
                {
                    throw "Bicep CLI failed its version check with exit code $bicepVersionExitCode."
                }

                $vmCreationScript = Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\30 Create Agent VMs.ps1'
                Invoke-LabScript -Path $vmCreationScript -Arguments @{
                    EnvironmentName    = $script:targetEnvironmentNames
                    BuildAgentPassword = $script:secureBuildAgentPassword
                }
                $script:secureBuildAgentPassword.Dispose()
                $script:secureBuildAgentPassword = $null
            }

        $agentsAlreadyConfigured = 'configure-agents' -in $script:BootstrapCheckpoint.CompletedStages
        $verifyNativeExport = -not $customizeWorkload -and (Get-M365DscWorkloadContract -RepositoryRoot $resolvedLocalPath).IsLegacy
        $agentDeploymentId = [string]$resumeIdentity.SecretStoreIdentity
        if (-not $agentDeploymentId) { throw 'The bootstrap session has no KDBX deployment identity; agent setup was not attempted.' }
        Invoke-BootstrapStage -Index 13 -Name 'configure-agents' `
            -Description 'Configure Azure DevOps agents on the new VMs' `
            -Action {
                $agentSetupScript = Join-Path -Path $repositoryRoot -ChildPath 'lab\Azure\31 Agent Setup.ps1'
                Write-Host '[Progress] Agent setup runs in a fresh PowerShell process and reuses the KDBX unlock for this bootstrap session.'
                Close-M365DscSecretStore
                Set-GitAuthorizationHeader -AuthorizationHeader $script:GitAuthorizationHeader
                try
                {
                    $agentArguments = @{
                        EnvironmentName = $script:targetEnvironmentNames
                        ExistingStoreOnly = $true
                        ExpectedDeploymentId = $agentDeploymentId
                        ProtectedStorePassword = $script:ProtectedKdbxPassword
                    }
                    if ($verifyNativeExport) { $agentArguments.WorkloadRepositoryPath = $resolvedLocalPath }
                    Invoke-BootstrapChildScript -Path $agentSetupScript -Arguments $agentArguments
                    if ($LASTEXITCODE -ne 0)
                    {
                        throw "Agent setup failed with exit code $LASTEXITCODE. See the child process error above."
                    }
                }
                finally
                {
                    Restore-GitAuthorizationHeader
                    $script:GitAuthorizationHeader = $null
                }
            }
        if ($agentsAlreadyConfigured -and $verifyNativeExport)
        {
            Write-Host '[Progress] Rechecking native export certificates with the KDBX unlock from this bootstrap session.'
            Close-M365DscSecretStore
            Invoke-BootstrapChildScript -Path (Join-Path $repositoryRoot 'lab\Azure\31 Agent Setup.ps1') -Arguments @{
                EnvironmentName = $script:targetEnvironmentNames
                ExistingStoreOnly = $true
                ExpectedDeploymentId = $agentDeploymentId
                ProtectedStorePassword = $script:ProtectedKdbxPassword
                VerifyExportOnly = $true
                WorkloadRepositoryPath = $resolvedLocalPath
            }
            if ($LASTEXITCODE -ne 0)
            {
                throw "Export certificate verification failed with exit code $LASTEXITCODE. See the child process error above."
            }
        }

        Write-Warning 'The worker VMs may require a restart after certificate and agent setup.'
        Write-Warning 'Restarting an Azure worker VM interrupts running Azure DevOps jobs and any session connected to that VM.'
        $restartConfirmation = Read-M365DscValidatedInput `
            -Prompt 'Type RESTART to restart all selected worker VMs now, or press Enter to skip' `
            -Rules 'Enter RESTART to approve; n/no or Enter skips the restart. q/quit/exit cancels.' `
            -AllowEmpty `
            -Validate {
                param($Value)
                if ($Value -and $Value -notin 'RESTART','n','no') { 'Choose RESTART, n/no, or press Enter to skip.' }
            }
        if ($restartConfirmation -eq 'RESTART')
        {
            Invoke-BootstrapChildScript -Path (Join-Path $repositoryRoot 'lab\Azure\31 Agent Setup.ps1') -Arguments @{
                EnvironmentName = $script:targetEnvironmentNames
                RestartOnly = $true
            }
            if ($LASTEXITCODE -ne 0)
            {
                throw "Worker VM restart failed with exit code $LASTEXITCODE. See the child process error above."
            }
        }
        else
        {
            Write-Host 'Worker VM restart skipped. Restart them later with Azure VM controls or rerun the approved restart step.' -ForegroundColor Yellow
        }
    }
    finally
    {
        Pop-Location
    }

    Save-BootstrapCheckpoint
    Write-Host "Azure lab bootstrap completed for '$script:OrganizationName/$script:ProjectName'." -ForegroundColor Green
    Write-Host 'Successful phase checkpoints are retained for subsequent runs. Use -Restart only to repeat completed provisioning.'
    Write-Host 'No DSC push pipeline was queued. Review and run tenant-changing pipelines explicitly.'
}
catch
{
    if (Test-M365DscInputCancellation -ErrorRecord $_)
    {
        Write-BootstrapStatus -Message "Input cancelled: bootstrap stopped during phase $($script:BootstrapPhase)/$($script:BootstrapPhaseCount). Completed checkpoints are retained." -Color Yellow
        return
    }
    Write-M365DscBootstrapLog -LogPath $script:BootstrapLogPath -Message ($_ | Out-String) -Level Error
    Write-Host "Bootstrap stopped during phase $($script:BootstrapPhase)/$($script:BootstrapPhaseCount). Detailed log: $script:BootstrapLogPath" -ForegroundColor Red
    throw
}
finally
{
    if ($script:BootstrapCheckpointLease) { $script:BootstrapCheckpointLease.Dispose(); $script:BootstrapCheckpointLease = $null }
    Write-Host "Detailed bootstrap log: $script:BootstrapLogPath" -ForegroundColor DarkCyan
    Restore-GitAuthorizationHeader
    if (Get-Command Clear-M365DscKdbxProtectedPassword -ErrorAction SilentlyContinue)
    {
        Clear-M365DscKdbxProtectedPassword
    }
    if (Get-Command Close-M365DscSecretStore -ErrorAction SilentlyContinue) { Close-M365DscSecretStore }
    $env:M365DSC_SECRET_BACKEND = $previousSecretBackend
    if ($script:secureBuildAgentPassword)
    {
        $script:secureBuildAgentPassword.Dispose()
    }
    $script:secureBuildAgentPassword = $null
    $script:GitAuthorizationHeader = $null
    $script:ProtectedKdbxPassword = $null
}
