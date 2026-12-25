. "$PSScriptRoot\InteractiveInput.ps1"
. "$PSScriptRoot\BootstrapCheckpointStore.ps1"
. "$PSScriptRoot\AzureLabStatus.ps1"

function Get-M365DscAzureLabOperation
{
    [CmdletBinding()]
    param ()

    @(
        @{
            Id = 'bootstrap'; Category = 'Setup'; Script = 'lab\Start Azure Lab.ps1'
            MenuGroup = 'Start here'; MenuLabel = 'Full setup / resume'
            FollowUp = 'None after a successful full run; confirm expected agents are Online. Deploying tenant configuration is a separate workflow.'
            DependsOn = @(); DependsOnAny = @()
            PrerequisiteNotes = 'None; orchestrates setup through agents and retains completed checkpoints.'
            Description = 'Full resumable Azure lab bootstrap (recommended first run). Requires elevation.'
            Impact = 'Provisions cloud resources and configures the machine, tenants, and Azure DevOps. Azure charges apply.'
        }
        @{
            Id = 'status'; Category = 'Validation'; Script = 'lab\Get Azure Lab Status.ps1'
            MenuGroup = 'Start here'; MenuLabel = 'Check provisioning status'
            FollowUp = 'Review failed/interrupted phases before retrying bootstrap. Complete is checkpoint evidence, not live resource health; no provisioning is performed.'
            DependsOn = @(); DependsOnAny = @()
            PrerequisiteNotes = 'Uses this checkout''s current deployment checkpoint. Legacy progress can be adopted once; historical checkpoints are not listed during normal use.'
            Description = 'Check bootstrap completion, dependency readiness, blocked steps, and recorded failures.'
            Impact = ''
        }
        @{
            Id = 'inventory'; Category = 'Validation'; Script = 'lab\Azure\99 Audit Pipeline Resources.ps1'
            MenuGroup = 'Start here'; MenuLabel = 'Audit pipeline resources'
            FollowUp = 'Resolve missing pipeline prerequisites; investigate any Owner assignment separately. This audit does not remediate resources or prove S360 clearance.'
            DependsOn = @(); DependsOnAny = @()
            PrerequisiteNotes = 'Requires an unlocked KDBX with the Azure DevOps PAT and tenant/subscription metadata, plus read access to Azure DevOps, Azure, and Microsoft Graph.'
            Description = 'Compare configured pipeline prerequisites with live Azure DevOps, Azure, and tenant resources; no changes are made.'
            Impact = ''
        }
        @{
            Id = 'prep'; Category = 'Setup'; Script = 'lab\Azure\00 Prep.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Prepare local machine'
            FollowUp = 'Initial setup: kdbx-credentials -> import -> apps -> connections -> devops -> yaml -> create -> agents; or use bootstrap.'
            DependsOn = @(); DependsOnAny = @()
            PrerequisiteNotes = 'None; use elevation. Standalone steps also need restored workshop dependencies.'
            Description = 'Prepare the local machine and project settings. Requires elevation.'
            Impact = 'Installs modules for all users, configures remoting, Git, and Azure defaults.'
        }
        @{
            Id = 'kdbx-credentials'; Category = 'Setup'; Script = 'lab\Azure\04 Setup Project Settings KDBX.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Initialize / unlock KDBX'
            FollowUp = 'Unlock only: none. Initial setup: import -> apps -> connections -> devops -> publish pipeline secrets (see guide) -> yaml -> create -> agents.'
            DependsOn = @('prep'); DependsOnAny = @()
            PrerequisiteNotes = 'KDBX is the only supported operator secret store.'
            Description = 'Initialize or unlock KDBX project credential storage.'
            Impact = 'Creates or unlocks the KDBX operator database, saves project credentials and its path, and migrates legacy tenant identifiers into encrypted storage. Does not switch the selected secret backend.'
        }
        @{
            Id = 'show-secrets'; Category = 'Setup'; Script = 'lab\Secrets\Kdbx\Show Operator Secrets.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Reveal KDBX secrets locally'
            FollowUp = 'None. Keep displayed values out of chat, Git, transcripts, and recordings.'
            DependsOn = @(); DependsOnAny = @()
            PrerequisiteNotes = 'Requires an existing KDBX database and restored dependencies; unlock and record selection occur in an isolated terminal process.'
            Description = 'Unlock an existing KDBX database and reveal selected stored values locally after explicit REVEAL confirmation. Does not modify credentials or workload configuration.'
            Impact = 'Exposes plaintext secrets in terminal scrollback. Do not use transcripts, recordings, redirection, CI, or chat tools.'
        }
        @{
            Id = 'import'; Category = 'Setup'; Script = 'lab\Azure\05 Import GitHub Repository.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Import / sync pipeline repository'
            FollowUp = 'Initial setup: apps -> connections -> devops -> yaml -> create -> agents. After a branch/content change: devops -> yaml; Kdbx secrets must be published before yaml.'
            DependsOn = @('prep', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Initialize or unlock the operator KDBX database first.'
            Description = 'Import or synchronize [Microsoft365Dsc](../docs/Glossary.md#microsoft365dsc) into the Azure DevOps workload repository and workload checkout. When GithubLocalPath is configured, also synchronize a separate GitHub source checkout and its public YAML.'
            Impact = 'Creates or updates the Azure DevOps project, Azure DevOps workload repository, workload branch, and configured local checkouts. GitHub source checkout edits remain uncommitted and are not pushed to GitHub.'
        }
        @{
            Id = 'apps'; Category = 'Setup'; Script = 'lab\Azure\10 Setup App Registrations.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Set up tenant applications'
            FollowUp = 'connections -> devops -> yaml; then create -> agents if workers are missing, or agents if certificates changed. Kdbx: publish pipeline secrets before yaml.'
            DependsOn = @('prep', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Initialize or unlock the operator KDBX database first.'
            Description = 'Create or reuse tenant app registrations using KDBX credential storage.'
            Impact = 'Registers applications, grants permissions, and stores credentials. Does not request credential rotation.'
        }
        @{
            Id = 'rotate-credentials'; Category = 'Setup'; Script = 'lab\Azure\12 Rotate App Credentials.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Rotate app credentials'
            FollowUp = 'Update worker certificates and Azure DevOps credential variables/secure files; validate tenant connections and pipeline jobs before retiring superseded Entra credentials. S360 clearance requires separate validation.'
            DependsOn = @('apps', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Requires existing tenant app registrations, KDBX access, and tenant administrator permissions. Rotates Setup, LCM, and Export certificates for each selected environment.'
            Description = 'Activate replacement certificates for the selected environments'' KDBX-bound tenant applications.'
            Impact = 'Changes tenant app credentials and KDBX. Worker certificates and Azure DevOps pipeline credentials are not updated automatically; dependent authentication can fail until updated.'
        }
        @{
            Id = 'connections'; Category = 'Validation'; Script = 'lab\Azure\11 Test Connection.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Test tenant connections'
            FollowUp = 'If setup is incomplete: devops -> yaml -> create -> agents (skip unchanged completed stages). Otherwise none; this test does not create missing resources.'
            DependsOn = @('apps'); DependsOnAny = @()
            PrerequisiteNotes = ''
            Description = 'Test configured tenant application connections.'
            Impact = ''
        }
        @{
            Id = 'devops'; Category = 'Setup'; Script = 'lab\Azure\20 Configure AzDo Project.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Configure Azure DevOps'
            FollowUp = 'Kdbx: publish pipeline secrets separately (see guide), then yaml. Next create -> agents if missing, or agents if registration/configuration changed.'
            DependsOn = @('import', 'apps'); DependsOnAny = @()
            PrerequisiteNotes = 'Run connections first to verify tenant authentication.'
            Description = 'Configure Azure DevOps environments, agents, pipelines, and pipeline credentials.'
            Impact = 'Updates Azure DevOps configuration and the configured pipeline repository.'
        }
        @{
            Id = 'yaml'; Category = 'Validation'; Script = 'lab\Azure\21 Test Pipeline YAML.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Validate pipeline YAML'
            FollowUp = 'If workers are missing: create -> agents; if only agent setup is missing: agents. Otherwise none; YAML compilation does not verify agent health.'
            DependsOn = @('devops'); DependsOnAny = @()
            PrerequisiteNotes = 'Needs the configured pipeline branch; does not need running workers.'
            Description = 'Compile pipeline YAML previews for a selected branch and environments; queues no runs.'
            Impact = ''
        }
        @{
            Id = 'development-vm'; Category = 'Development'; Script = 'lab\Azure\32 Manage Development VM.ps1'
            MenuGroup = 'Private development'; MenuLabel = 'Private dev VM / VPN lifecycle'
            FollowUp = 'Use the development sub-menu for connection instructions, start/stop, disk-preserving removal, restore, or permanent removal. VPN and storage charges continue while stopped.'
            DependsOn = @('prep', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Targets only the FIRST environment in Azure.yml, not selected worker environments. Needs Azure resource permissions and Bicep; no Azure DevOps or app-registration access is required.'
            Description = 'Manage a separate private Windows development VM and Entra-authenticated point-to-site VPN, including independent recovery OS disks.'
            Impact = 'Can create billable resources or permanently delete development infrastructure/disks; the child prompts for each destructive action. Workers remain separate.'
        }
        @{
            Id = 'create'; Category = 'Workers'; Script = 'lab\Azure\30 Create Agent VMs.ps1'
            MenuGroup = 'Workers'; MenuLabel = 'Create worker VMs'
            FollowUp = 'agents is required for new/recreated workers; run devops -> yaml first if not configured. VM creation alone does not make workers pipeline-ready.'
            DependsOn = @('apps', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Bicep must be installed; bootstrap installs it when needed.'
            Description = 'Create or reuse Azure worker VMs.'
            Impact = 'Creates Azure compute and networking resources. Azure charges apply.'
        }
        @{
            Id = 'start'; Category = 'Workers'; Script = 'lab\Azure\88 Start Workers.ps1'
            MenuGroup = 'Workers'; MenuLabel = 'Start workers'
            FollowUp = 'Confirm expected agents return Online; use agents only if registration/certificates need repair. Use requeue only for interrupted runs that should finish.'
            DependsOn = @('create'); DependsOnAny = @()
            PrerequisiteNotes = 'Only needed when existing workers are stopped; newly created VMs are already running.'
            Description = 'Start existing worker VMs.'
            Impact = 'Starts Azure compute billing for stopped workers.'
        }
        @{
            Id = 'agents'; Category = 'Workers'; Script = 'lab\Azure\31 Agent Setup.ps1'
            MenuGroup = 'Workers'; MenuLabel = 'Configure worker agents'
            FollowUp = 'Confirm expected agents are Online with the correct environment capabilities; run yaml if not yet validated. No tenant deployment is required to complete provisioning.'
            DependsOn = @('create', 'devops', 'apps'); DependsOnAny = @()
            PrerequisiteNotes = 'Workers must be running; use start if stopped.'
            Description = 'Install certificates and configure worker build agents.'
            Impact = 'Updates worker software, certificates, and Azure DevOps agent registration.'
        }
        @{
            Id = 'sequential'; Category = 'Pipelines'; Script = 'lab\Azure\41 Run Pipelines Sequentially.ps1'
            MenuGroup = 'Pipelines'; MenuLabel = 'Run pipelines sequentially'
            FollowUp = 'After success: none for provisioning. On failure, review partial changes, fix the cause, then rerun the selected pipeline; use requeue for canceled runs only.'
            DependsOn = @('devops', 'agents'); DependsOnAny = @()
            PrerequisiteNotes = 'Workers must be running (start if stopped); push the current development branch to Azure DevOps. Validate with yaml first.'
            Description = 'Queue selected pipelines sequentially and wait for completion.'
            Impact = 'Runs pushed pipeline content on the current development Git branch; push/reapply can change tenants.'
        }
        @{
            Id = 'parallel'; Category = 'Pipelines'; Script = 'lab\Azure\41 Run Pipelines In Parallel.ps1'
            MenuGroup = 'Pipelines'; MenuLabel = 'Run pipelines in parallel'
            FollowUp = 'After success: none for provisioning. On failure, review partial changes, fix the cause, then rerun only affected pipelines; use requeue for canceled runs only.'
            DependsOn = @('devops', 'agents'); DependsOnAny = @()
            PrerequisiteNotes = 'Alternative to sequential, not a follow-up. Workers must be running (start if stopped); push the branch and validate with yaml first.'
            Description = 'Run independent pipelines in parallel. When selected together, require export -> deltaReport and push -> reapply -> test to succeed in order. Separate batches and manual runs are not locked.'
            Impact = 'Runs pushed pipeline content on the current development Git branch; push/reapply can change tenants.'
        }
        @{
            Id = 'cancel'; Category = 'Pipelines'; Script = 'lab\Azure\42 Cancel Running Pipelines.ps1'
            MenuGroup = 'Pipelines'; MenuLabel = 'Cancel pipeline runs'
            FollowUp = 'Review partially applied tenant changes. Use requeue only if canceled work should finish, then verify its result; cancellation does not roll back changes.'
            DependsOn = @('devops'); DependsOnAny = @()
            PrerequisiteNotes = 'Needs active runs, queued by sequential, parallel, or Azure DevOps directly.'
            Description = 'Cancel running instances of selected workshop pipelines.'
            Impact = 'Interrupts active pipeline runs; work already applied is not rolled back.'
        }
        @{
            Id = 'requeue'; Category = 'Pipelines'; Script = 'lab\Azure\43 Requeue Canceled Pipelines.ps1'
            MenuGroup = 'Pipelines'; MenuLabel = 'Requeue canceled runs'
            FollowUp = 'Monitor replacement runs in Azure DevOps through successful completion; requeue only queues runs, it does not wait. Resolve failures before rerunning.'
            DependsOn = @('devops', 'agents'); DependsOnAny = @()
            PrerequisiteNotes = 'Needs canceled runs (cancel or Azure DevOps); workers must be running (start if stopped).'
            Description = 'Select and requeue canceled pipeline runs (default lookback: 30 days).'
            Impact = 'Reexecutes selected canceled runs; deployments can change tenants.'
        }
        @{
            Id = 'preview-drift'; Category = 'Validation'; Script = 'lab\Azure\46 Preview Delta Report Drift.ps1'
            MenuGroup = 'Optional drift exercises'; MenuLabel = 'Preview drift exercises'
            FollowUp = 'None: preview changes no tenant state. drift and drift-remaining are optional exercises, not requirements for stable provisioning.'
            DependsOn = @('apps'); DependsOnAny = @()
            PrerequisiteNotes = 'For meaningful results, first deploy the Test baseline using sequential or parallel with the push pipeline.'
            Description = 'Preview both drift exercises with WhatIf; no tenant changes.'
            Impact = ''
        }
        @{
            Id = 'drift'; Category = 'Exercises'; Script = 'lab\Azure\44 Introduce Delta Report Drift.ps1'
            MenuGroup = 'Optional drift exercises'; MenuLabel = 'Drift: first resources'
            FollowUp = 'Preview: none. After apply: run drift in restore mode with its rollback file. After restore: verify the Test tenant, using the test pipeline via sequential OR parallel.'
            DependsOn = @('apps'); DependsOnAny = @()
            PrerequisiteNotes = 'Apply needs the Test baseline deployed via sequential or parallel (push); review preview-drift first. Restore needs this exercise''s rollback file.'
            Description = 'Preview, apply, or restore the first Test-tenant drift exercise.'
            Impact = 'Apply/restore changes Test-tenant app, group, and policy configuration.'
        }
        @{
            Id = 'drift-remaining'; Category = 'Exercises'; Script = 'lab\Azure\45 Introduce Remaining Delta Report Drift.ps1'
            MenuGroup = 'Optional drift exercises'; MenuLabel = 'Drift: remaining resources'
            FollowUp = 'Preview: none. After apply: run drift-remaining in restore mode with its own rollback file. After restore: verify the Test tenant, using the test pipeline via sequential OR parallel.'
            DependsOn = @('apps'); DependsOnAny = @()
            PrerequisiteNotes = 'Same baseline as drift, but does not require running drift. Review preview-drift first; restore needs this exercise''s rollback file.'
            Description = 'Preview, apply, or restore the remaining Test-tenant drift exercise.'
            Impact = 'Apply/restore changes Test-tenant configuration. Review the script and rollback instructions.'
        }
        @{
            Id = 'stop'; Category = 'Workers'; Script = 'lab\Azure\89 Stop Workers.ps1'
            MenuGroup = 'Shutdown and cleanup'; MenuLabel = 'Stop / deallocate workers'
            FollowUp = 'None if intentionally parked (not pipeline-ready). To resume: start -> confirm agents Online; use requeue only for interrupted runs that should finish.'
            DependsOn = @('create'); DependsOnAny = @()
            PrerequisiteNotes = 'Wait for pipeline runs to finish, or use cancel before stopping active workers.'
            Description = 'Stop and deallocate running worker VMs.'
            Impact = 'Interrupts workers and any running agent jobs. Storage and networking charges can remain.'
        }
        @{
            Id = 'remove'; Category = 'Cleanup'; Script = 'lab\Azure\96 Remove Workers.ps1'
            MenuGroup = 'Shutdown and cleanup'; MenuLabel = 'REMOVE workers (destructive)'
            FollowUp = 'None if intentionally decommissioned (not pipeline-ready). To reprovision workers: create -> agents; run devops -> yaml first if that configuration also needs rebuilding.'
            DependsOn = @('create', 'devops', 'apps'); DependsOnAny = @()
            PrerequisiteNotes = 'Finish or cancel active runs first. stop is optional; removal is irreversible.'
            Description = 'Remove worker resources, worker identities, and agent registrations.'
            Impact = 'Deletes worker identities, VMs, disks, snapshots, networking, and eligible managed resource groups. This cannot be undone. Review the target environments carefully.'
        }
        @{
            Id = 'remove-apps'; Category = 'Cleanup'; Script = 'lab\Azure\98 Cleanup App Registrations.ps1'
            MenuGroup = 'Shutdown and cleanup'; MenuLabel = 'REMOVE app registrations (destructive)'
            FollowUp = 'Re-run app setup and update pipeline credentials before using the lab again. KDBX certificates are retained.'
            DependsOn = @(); DependsOnAny = @()
            PrerequisiteNotes = 'Remove workers and their Azure DevOps agent registrations first. Requires the original KDBX database and tenant administrator permissions.'
            Description = 'Remove KDBX-bound tenant app registrations and their permissions after worker cleanup.'
            Impact = 'Revokes app permissions and deletes the selected deployment app registrations. Pipelines and other consumers using them will stop working.'
        }
        @{
            Id = 'remove-unbound-apps'; Category = 'Cleanup'; Script = 'lab\Azure\97 Cleanup Unbound App Registrations.ps1'
            MenuGroup = 'Shutdown and cleanup'; MenuLabel = 'REMOVE unbound apps'
            FollowUp = 'Check remaining service principals, grants, Azure roles, and pipeline consumers separately; this operation does not clean them up or update checkpoints.'
            DependsOn = @(); DependsOnAny = @()
            PrerequisiteNotes = 'Requires an existing KDBX with tenant metadata and Graph app-management permissions. Registrations bound in this KDBX are skipped; use remove-apps for those.'
            Description = 'Find name-matching app registrations and individually review unbound candidates for deletion.'
            Impact = 'Deletes explicitly confirmed app registrations, including potentially active apps from other deployments. Verify ownership and all consumers before confirming each candidate.'
        }
    ) | ForEach-Object { [pscustomobject]$_ }
}

function Read-M365DscAzureLabArgument
{
    param ([Parameter(Mandatory)]$Operation)

    $arguments = @{}
    if ($Operation.Id -in 'apps', 'rotate-credentials', 'connections', 'yaml', 'create', 'agents', 'start', 'stop', 'remove', 'remove-apps', 'remove-unbound-apps', 'inventory')
    {
        $rules = 'Enter configured environment names separated by commas (for example Test,Dev). Enter selects all configured environments.'
        $value = Read-M365DscValidatedInput -Prompt 'Environments' -Rules $rules -AllowEmpty -Validate {
            param($Value)
            if ($Value -and $Value -notmatch '^[A-Za-z][A-Za-z0-9_]*(\s*,\s*[A-Za-z][A-Za-z0-9_]*)*$')
            {
                'Use comma-separated environment names starting with a letter, followed by letters, digits, or underscores.'
            }
        }
        if ($value) { $arguments.EnvironmentName = @($value -split '\s*,\s*' | Select-Object -Unique) }
    }
    if ($Operation.Id -in 'parallel', 'sequential', 'cancel')
    {
        $value = Read-M365DscValidatedInput -Prompt 'Pipeline names' `
            -Rules 'Comma-separated build, export, deltaReport, push, reapply, test. Enter selects all six.' -AllowEmpty -Validate {
                param($Value)
                $names = @($Value -split '\s*,\s*')
                if ($Value -and @($names | Where-Object { $_ -notin 'build', 'export', 'deltaReport', 'push', 'reapply', 'test' }).Count)
                {
                    'Choose only the listed pipeline names, separated by commas.'
                }
            }
        if ($value) { $arguments.PipelineNames = @($value -split '\s*,\s*' | Select-Object -Unique) }
    }
    if ($Operation.Id -in 'drift', 'drift-remaining')
    {
        $mode = Read-M365DscValidatedInput -Prompt 'Exercise mode' `
            -Rules 'Choose preview, apply, or restore. Enter defaults to preview.' -DefaultValue preview -Validate {
                param($Value) if ($Value -notin 'preview', 'apply', 'restore') { 'Choose preview, apply, or restore.' }
            }
        if ($mode -eq 'preview') { $arguments.WhatIf = $true }
        if ($mode -eq 'restore')
        {
            $arguments.RestoreFrom = Read-M365DscValidatedInput -Prompt 'Rollback file' `
                -Rules 'Enter the full path of the existing rollback file created by this exercise.' -Validate {
                    param($Value)
                    if (-not [IO.Path]::IsPathFullyQualified($Value) -or -not (Test-Path -LiteralPath $Value -PathType Leaf))
                    {
                        'Provide the full path to an existing rollback file.'
                    }
                }
        }
    }
    return $arguments
}

function Write-M365DscAzureLabDetail
{
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$Text,
        [ConsoleColor]$ForegroundColor = 'Gray',
        [switch]$NoWrap
    )

    $prefix = '  {0,-11}: ' -f $Label
    if ($NoWrap)
    {
        Write-Host "$prefix$Text" -ForegroundColor $ForegroundColor
        return
    }
    $line = $prefix
    foreach ($word in ($Text -split '\s+'))
    {
        if ($line.Length -gt $prefix.Length -and $line.Length + $word.Length + 1 -gt 78)
        {
            Write-Host $line -ForegroundColor $ForegroundColor
            $line = ' ' * $prefix.Length
        }
        if ($line.Length -gt $prefix.Length) { $line += ' ' }
        $line += $word
    }
    Write-Host $line -ForegroundColor $ForegroundColor
}

function Show-M365DscAzureLabOperationDetail
{
    param(
        [Parameter(Mandatory)]$Operation,
        [Parameter(Mandatory)]$Status,
        [switch]$IncludeImpact
    )

    Write-Host ("`n  {0} - {1} [{2}]`n" -f $Operation.Id, $Operation.MenuLabel, $Status.Status) `
        -ForegroundColor (Get-M365DscAzureLabStatusColor -Status $Status.Status)
    Write-M365DscAzureLabDetail -Label Purpose -Text $Operation.Description
    $dependencies = @(
        if ($Operation.DependsOn.Count) { $Operation.DependsOn -join ' + ' }
        if ($Operation.DependsOnAny.Count) { '(' + ($Operation.DependsOnAny -join ' OR ') + ')' }
    )
    $dependencyText = if ($dependencies.Count) { $dependencies -join ' + ' } else { 'none' }
    Write-M365DscAzureLabDetail -Label 'Depends on' -Text "$dependencyText. $($Operation.PrerequisiteNotes)" -ForegroundColor DarkGray
    Write-M365DscAzureLabDetail -Label Status -Text $Status.Reason -ForegroundColor (Get-M365DscAzureLabStatusColor -Status $Status.Status)
    Write-M365DscAzureLabDetail -Label 'Follow-up' -Text $Operation.FollowUp -ForegroundColor Yellow
    if ($IncludeImpact -and $Operation.Impact)
    {
        Write-M365DscAzureLabDetail -Label Impact -Text $Operation.Impact -ForegroundColor Yellow
    }
    Write-M365DscAzureLabDetail -Label Script -Text $Operation.Script -ForegroundColor DarkGray -NoWrap
    Write-Host ''
}

function Show-M365DscAzureLabMenuHelp
{
    Write-Host "`n  Menu help`n" -ForegroundColor Cyan
    Write-Host '  Number or ID       Run one operation (existing confirmations still apply).'
    Write-Host '  details <number/ID> Inspect prerequisites, status, follow-up, and script.'
    Write-Host '  status             Full checkpoint report; no cloud changes.'
    Write-Host '  0 / q / quit / exit Leave the menu.'
    Write-Host "`n  Colors and status"
    foreach ($entry in @(
            @{ Color = 'Green'; Text = 'Complete - saved bootstrap completion' }
            @{ Color = 'Cyan'; Text = 'Ready - no unmet recorded prerequisites' }
            @{ Color = 'Yellow'; Text = 'Blocked / Cancelled / Interrupted - review details' }
            @{ Color = 'Red'; Text = 'Failed, or a destructive cleanup operation' }
            @{ Color = 'Magenta'; Text = 'Running - recorded bootstrap process is active' }
            @{ Color = 'DarkGray'; Text = 'Unknown / Not applicable - unavailable evidence' }
        ))
    {
        Write-Host ("    {0}: {1}" -f $entry.Color, $entry.Text) -ForegroundColor $entry.Color
    }
    Write-Host "`n  Complete is not live health; Ready does not check runtime conditions."
    Write-Host '  Depends on: + means all; OR means any listed alternative. Prerequisites'
    Write-Host '  have their own dependencies. Follow-ups are guidance, not automatic runs.'
    Write-Host '  Standalone actions do not set full-bootstrap completion markers.'
    Write-Host ''
}

function Invoke-M365DscAzureLabOperation
{
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Interactive operation summary and completion status.')]
    [CmdletBinding(SupportsShouldProcess = $true)]
    param (
        [Parameter(Mandatory)]
        [string]$Id
    )

    $operation = Get-M365DscAzureLabOperation | Where-Object Id -EQ $Id
    if (-not $operation) { throw "Unknown Azure lab operation '$Id'." }
    $repositoryRoot = (Resolve-Path -LiteralPath "$PSScriptRoot\..").Path
    $scriptPath = Join-Path $repositoryRoot $operation.Script
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf))
    {
        throw "The selected operation script is missing: '$scriptPath'. Update this [Orchestrator/Bootstrapper](../docs/Glossary.md#orchestrator-bootstrapper) before retrying."
    }
    if (-not $PSCmdlet.ShouldProcess($scriptPath, "Run Azure lab operation '$Id'")) { return }
    if ($Id -eq 'status')
    {
        Show-M365DscAzureLabStatus -SelectCheckpoint
        return
    }
    $status = Get-M365DscAzureLabStatus | Where-Object Id -EQ $Id
    Show-M365DscAzureLabOperationDetail -Operation $operation -Status $status
    Write-M365DscAzureLabDetail -Label Checkout -Text $repositoryRoot -ForegroundColor DarkGray -NoWrap
    $arguments = Read-M365DscAzureLabArgument -Operation $operation
    if ($arguments.PipelineBranch)
    {
        Write-Host "Pipeline branch: refs/heads/$($arguments.PipelineBranch)" -ForegroundColor Cyan
    }
    if ($Id -in 'apps', 'rotate-credentials', 'connections', 'yaml', 'create', 'agents', 'start', 'stop', 'remove', 'remove-apps', 'remove-unbound-apps', 'inventory')
    {
        $scope = if ($arguments.EnvironmentName) { $arguments.EnvironmentName -join ', ' } else { 'ALL configured environments' }
        Write-Host "Environment scope: $scope" -ForegroundColor Yellow
    }
    $isPreview = $arguments.ContainsKey('WhatIf') -and $arguments.WhatIf
    if ($operation.Impact -and -not $isPreview)
    {
        Write-Warning $operation.Impact
        $phrase = switch ($Id) {
            'remove' { 'REMOVE WORKERS' }
            'remove-apps' { 'REMOVE APPS' }
            'remove-unbound-apps' { 'REVIEW APPS' }
            'rotate-credentials' { 'ROTATE APP CREDENTIALS' }
            default { 'RUN' }
        }
        $confirmation = Read-M365DscValidatedInput -Prompt 'Confirm operation' `
            -Rules "Type $phrase to proceed; Enter or CANCEL returns to the menu." -DefaultValue CANCEL -Validate {
                param($Value) if ($Value -cnotin $phrase, 'CANCEL') { "Type $phrase or CANCEL." }
            }
        if ($confirmation -cne $phrase)
        {
            Write-Host 'Operation not started.'
            return
        }
    }
    if ($Id -eq 'remove-apps') { $arguments.Confirm = $false }
    $runnerArguments = @{
        ScriptPath = $scriptPath
        Arguments = $arguments
        WorkingDirectory = $repositoryRoot
    }
    if ($Id -notin 'bootstrap', 'prep')
    {
        $modulesPath = Join-Path $repositoryRoot 'output\RequiredModules'
        if (-not (Test-Path -LiteralPath $modulesPath -PathType Container))
        {
            throw 'Restored dependencies are missing. Run the full bootstrap first, or follow the dependency restoration instructions in docs\GettingStarted Azure.md.'
        }
        $runnerArguments.RequiredModulesPath = $modulesPath
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    & "$PSScriptRoot\Invoke Isolated Script.ps1" @runnerArguments -ErrorAction Stop
    Write-Host "Operation '$Id' completed in $([math]::Round($timer.Elapsed.TotalSeconds, 1)) seconds." -ForegroundColor Green
    Write-Host "Follow-up: $($operation.FollowUp)" -ForegroundColor Yellow
}

function Start-M365DscAzureLabMenu
{
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Interactive menu rendering, not pipeline output.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Menu dispatches to Invoke-M365DscAzureLabOperation, which implements ShouldProcess and change confirmation.')]
    [CmdletBinding()]
    param ()

    $operations = @(Get-M365DscAzureLabOperation)
    while ($true)
    {
        $statuses = @{}
        foreach ($status in Get-M365DscAzureLabStatus) { $statuses[$status.Id] = $status }
        Write-Host "`n  Azure lab management" -ForegroundColor Cyan
        Write-Host ("  Bootstrap: [{0}] | Saved progress, not live resource health." -f $statuses['bootstrap'].Status)
        $tip = switch ($statuses['bootstrap'].Status)
        {
            Complete { 'Recorded setup is complete; status shows the evidence.' }
            Ready { 'Next: bootstrap resumes setup; details <ID> shows prerequisites.' }
            Running { 'Bootstrap is running. Avoid starting another provisioning operation.' }
            Unknown { 'Next: status explains unknown progress and legacy adoption.' }
            default { 'Review details bootstrap before explicitly retrying setup.' }
        }
        Write-Host "  $tip" -ForegroundColor DarkGray
        $previousGroup = $null
        for ($index = 0; $index -lt $operations.Count; $index++)
        {
            $operation = $operations[$index]
            if ($operation.MenuGroup -ne $previousGroup)
            {
                Write-Host ''
                Write-Host "  $($operation.MenuGroup)" -ForegroundColor Cyan
                $previousGroup = $operation.MenuGroup
            }
            $status = $statuses[$operation.Id]
            $color = if ($operation.Id -in 'remove', 'remove-apps', 'remove-unbound-apps') { 'Red' } else { Get-M365DscAzureLabStatusColor -Status $status.Status }
            Write-Host ('  [{0,2}] {1,-16} {2,-16} {3}' -f ($index + 1), $operation.Id, "[$($status.Status)]", $operation.MenuLabel) -ForegroundColor $color
        }
        Write-Host "`n  [ 0] Exit     details <number/ID>     help (colors and safety notes)"
        Write-Host '  Details are shown before execution; existing confirmations still apply.' -ForegroundColor DarkGray
        try
        {
            $selection = Read-M365DscValidatedInput -Prompt 'Operation' `
                -Rules 'ID/number; details; help' -Validate {
                    param($Value)
                    if ($Value -in 'help', '?') { return }
                    $isDetails = $Value -match '^(?:details|d)\s+(.+)$'
                    $target = if ($isDetails) { $Matches[1] } else { $Value }
                    $number = 0
                    $minimum = if ($isDetails) { 1 } else { 0 }
                    if ($target -notin $operations.Id -and
                        (-not [int]::TryParse($target, [ref]$number) -or $number -lt $minimum -or $number -gt $operations.Count))
                    {
                        'Choose a displayed number/ID, details <number/ID>, help, or 0.'
                    }
                }
        }
        catch
        {
            if (Test-M365DscInputCancellation -ErrorRecord $_) { return }
            throw
        }
        try
        {
            $isHelp = $selection -in 'help', '?'
            $detailsOnly = $selection -match '^(?:details|d)\s+(.+)$'
            if ($detailsOnly) { $selection = $Matches[1] }
            $number = 0
            if ([int]::TryParse($selection, [ref]$number))
            {
                if ($number -eq 0) { return }
                $selection = $operations[$number - 1].Id
            }
            if ($isHelp) { Show-M365DscAzureLabMenuHelp }
            elseif ($detailsOnly)
            {
                $operation = $operations | Where-Object Id -EQ $selection
                Show-M365DscAzureLabOperationDetail -Operation $operation -Status $statuses[$selection] -IncludeImpact
            }
            else
            {
                Invoke-M365DscAzureLabOperation -Id $selection -ErrorAction Stop
            }
        }
        catch
        {
            if (Test-M365DscInputCancellation -ErrorRecord $_)
            {
                Write-Host 'Operation cancelled; returning to the menu.'
            }
            else
            {
                Write-Error -ErrorRecord $_ -ErrorAction Continue
                Write-Warning 'Operation failed. Partial changes may remain. Review the error before selecting it again; no automatic retry was performed.'
            }
        }
        try
        {
            $null = Read-M365DscValidatedInput -Prompt 'Back' -Rules 'Press Enter to return to the menu.' -AllowEmpty -Validate {
                param($Value) if ($Value) { 'Press Enter, or q to return to the menu.' }
            }
        }
        catch
        {
            if (-not (Test-M365DscInputCancellation -ErrorRecord $_)) { throw }
        }
    }
}

Export-ModuleMember -Function Get-M365DscAzureLabOperation, Get-M365DscAzureLabStatus, Invoke-M365DscAzureLabOperation, Start-M365DscAzureLabMenu
