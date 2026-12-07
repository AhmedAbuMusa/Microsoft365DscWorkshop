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
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Set up / rotate app certificates'
            FollowUp = 'Setup: connections -> devops -> pipeline-creds -> yaml. Replacement: connections -> devops -> agents -> pipeline-creds -> yaml, then validate dependent workflows before retiring old credentials.'
            DependsOn = @('prep', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Initialize or unlock the operator KDBX database first.'
            Description = 'Choose normal application setup (default) or planned certificate replacement for all three application roles in the selected environments.'
            Impact = 'Setup registers applications and grants permissions. Explicit replacement changes active KDBX certificates after token validation, retaining old Entra credentials and encrypted history; dependent updates remain required.'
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
            Id = 'pipeline-creds'; Category = 'Setup'; Script = 'lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1'
            MenuGroup = 'Provisioning and validation'; MenuLabel = 'Guide / publish pipeline credentials'
            FollowUp = 'Run yaml, verify agents Online, then validate dependent authentication. Native delivery must be completed manually; publishing alone does not validate pipelines or retire old credentials.'
            DependsOn = @('devops', 'apps'); DependsOnAny = @()
            PrerequisiteNotes = 'Guidance is read-only. Protected publication requires CustomizeWorkload=true and the existing adapted Azure DevOps credential-delivery contract.'
            Description = 'Choose native-workload credential guidance (default), or explicitly publish protected KDBX pipeline credentials with optional LCM certificate delivery.'
            Impact = 'Publication updates Azure DevOps secret variables and Secure Files, not Git files. Native guidance changes nothing. Never enable customization solely to bypass an unchanged workload''s native credential-delivery requirements.'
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
            Id = 'create'; Category = 'Workers'; Script = 'lab\Azure\30 Create Agent VMs.ps1'
            MenuGroup = 'Workers'; MenuLabel = 'Create worker VMs'
            FollowUp = 'agents is required for new/recreated workers; run devops -> yaml first if not configured. VM creation alone does not make workers pipeline-ready.'
            DependsOn = @('apps', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Bicep must be installed; bootstrap installs it when needed.'
            Description = 'Create or reuse Azure worker VMs and configure security monitoring. Existing VMs missing host encryption require explicit maintenance first.'
            Impact = 'Creates Azure compute, networking, policy and Log Analytics resources. Azure compute and log-ingestion charges apply.'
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
            Id = 'worker-security'; Category = 'Workers'; Script = 'lab\Azure\32 Configure Worker Security.ps1'
            MenuGroup = 'Workers'; MenuLabel = 'Configure worker security'
            FollowUp = 'Select worker-security again: preview -> apply (or approved maintenance) -> validate. Keep agents disabled during changes; after validation, verify they are Online and re-enable them. Reinstallation is normally unnecessary.'
            DependsOn = @('apps', 'kdbx-credentials'); DependsOnAny = @()
            PrerequisiteNotes = 'Requires an existing worker, Bicep, policy/RBAC permissions and Log Analytics access. Drain all selected VM agents first. Deallocation requires the explicit maintenance choice and confirmation.'
            Description = 'Choose preview (default), apply without downtime permission, approved deallocation maintenance, or read-only validation of worker security controls.'
            Impact = 'Creates or updates VM security, policy assignments, remediation tasks and a dedicated Log Analytics workspace/DCR per resource group. Ingestion charges apply; no credentials are retired.'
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
    ) | ForEach-Object { [pscustomobject]$_ }
}

function Read-M365DscAzureLabArgument
{
    param ([Parameter(Mandatory)]$Operation)

    $arguments = @{}
    if ($Operation.Id -in 'apps', 'connections', 'pipeline-creds', 'yaml', 'create', 'agents', 'worker-security', 'start', 'stop', 'remove')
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
    if ($Operation.Id -eq 'worker-security')
    {
        Write-Host '  preview: target selection only; not a compliance scan (default).' -ForegroundColor Cyan
        Write-Host '  apply: deploy controls; refuses required deallocation without permission.' -ForegroundColor Yellow
        Write-Host '  maintenance: allow deallocation to enable host encryption; downtime.' -ForegroundColor Red
        Write-Host '  validate: check extensions, policy, DCR and actual log ingestion; read-only.' -ForegroundColor Cyan
        $mode = Read-M365DscValidatedInput -Prompt 'Worker security mode' `
            -Rules 'Choose preview, apply, maintenance, or validate. Enter defaults to preview.' -DefaultValue preview -Validate {
                param($Value) if ($Value -notin 'preview','apply','maintenance','validate') { 'Choose preview, apply, maintenance, or validate.' }
            }
        switch ($mode)
        {
            preview { $arguments.WhatIf = $true }
            maintenance { $arguments.AllowDeallocate = $true }
            validate { $arguments.ValidateOnly = $true }
        }
    }
    if ($Operation.Id -eq 'apps')
    {
        $mode = Read-M365DscValidatedInput -Prompt 'Application mode' `
            -Rules 'Choose setup (Enter) or rotate. Rotate replaces all three role certificates in each selected environment; old Entra credentials are retained.' `
            -DefaultValue setup -Validate {
                param($Value) if ($Value -notin 'setup','rotate') { 'Choose setup or rotate.' }
            }
        if ($mode -eq 'rotate') { $arguments.RotateCredentials = $true }
    }
    if ($Operation.Id -eq 'pipeline-creds')
    {
        $mode = Read-M365DscValidatedInput -Prompt 'Pipeline credential mode' `
            -Rules 'Choose guide (Enter) for native delivery instructions, or publish for protected adapted delivery (requires CustomizeWorkload=true).' `
            -DefaultValue guide -Validate {
                param($Value) if ($Value -notin 'guide','publish') { 'Choose guide or publish.' }
            }
        if ($mode -eq 'guide') { $arguments.GuidanceOnly = $true }
        else
        {
            $includeLcm = Read-M365DscValidatedInput -Prompt 'Include LCM certificate in protected pipeline delivery' `
                -Rules 'Choose yes or no. Enter defaults to no; choose yes only if the selected workload requires the LCM certificate in pipelines.' `
                -DefaultValue no -Validate {
                    param($Value) if ($Value -notin 'yes','no') { 'Choose yes or no.' }
                }
            if ($includeLcm -eq 'yes') { $arguments.IncludeLcmCertificate = $true }
        }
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
    Write-Host '  maintenance        Guided rollout steps for existing VMs and certificates.'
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

function Show-M365DscAzureLabMaintenanceGuide
{
    Write-Host "`n  Existing deployment maintenance (guidance only)`n" -ForegroundColor Cyan
    foreach ($step in @(
        '1. Confirm ProjectSettings.yml, Azure.yml and the bound KDBX identify the intended deployment. DSC and DSC79 need their own matching settings/database; do not switch by renaming ProjectName alone.',
        '2. In Azure DevOps agent pools, disable ALL agents on each selected VM and wait for active jobs to finish. This is manual: the menu does not drain agents or cancel jobs.',
        '3. Select worker-security, choose environments, and use preview first. Then apply without downtime permission, or maintenance with explicit DEALLOCATE WORKERS confirmation during an approved window.',
        '4. Select worker-security again and choose validate. Wait/retry for policy evaluation and log ingestion. Deployment success is not compliance evidence. No VM recreation is required.',
        '5. Only if the flagged applications match this deployment, select apps -> rotate. Confirm ROTATE CERTIFICATES after reviewing scope and draining agents. This replaces three role certificates per environment; it does not retire old Entra credentials.',
        '6. After certificate replacement, select connections -> devops -> agents -> pipeline-creds -> yaml. Keep agents drained while updating credentials; agents can restart services. pipeline-creds offers native guidance by default or protected publication only when customization is enabled.',
        '7. Verify agents Online and manually re-enable them. Run appropriate low-impact workflow/authentication checks using sequential or parallel. Avoid push/reapply unless tenant changes are intended. For VM-only maintenance, agent setup is normally unnecessary.',
        '8. After all dependent authentication passes, retire only the exact superseded Entra credential through the approved change process. Record evidence/owners/ETAs in S360 and request an AzTS rescan; closure can take up to 72 hours. Retirement and S360 updates are manual.'
    ))
    {
        Write-M365DscAzureLabDetail -Label Step -Text $step
        Write-Host ''
    }
    Write-Host '  Run one operation at a time; follow-ups are not executed automatically.' -ForegroundColor Yellow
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
    if ($Id -in 'apps', 'connections', 'pipeline-creds', 'yaml', 'create', 'agents', 'worker-security', 'start', 'stop', 'remove')
    {
        $scope = if ($arguments.EnvironmentName) { $arguments.EnvironmentName -join ', ' } else { 'ALL configured environments' }
        Write-Host "Environment scope: $scope" -ForegroundColor Yellow
    }
    $isPreview = $arguments.ContainsKey('WhatIf') -and $arguments.WhatIf
    $isReadOnly = $isPreview -or $arguments.ValidateOnly -or $arguments.GuidanceOnly
    $followUp = $operation.FollowUp
    if ($Id -eq 'worker-security')
    {
        $modeText = if ($isPreview) { 'Preview: no security deployment; not a compliance scan.' }
            elseif ($arguments.ValidateOnly) { 'Validation: read-only policy, extension and log-ingestion checks.' }
            elseif ($arguments.AllowDeallocate) { 'Maintenance: deallocation allowed; selected VMs may restart.' }
            else { 'Apply: no deallocation permission; blocks if maintenance is required.' }
        Write-Host $modeText -ForegroundColor $(if ($isReadOnly) { 'Cyan' } else { 'Yellow' })
        $followUp = if ($isPreview) { 'Confirm deployment scope, manually drain agents, then select worker-security -> apply or approved maintenance. Preview is not compliance evidence.' }
            elseif ($arguments.ValidateOnly) { 'Security validation passed. If no certificate work remains, verify agents Online and manually re-enable them. If replacing certificates, keep agents drained and follow maintenance guidance before returning to service.' }
            else { 'Select worker-security -> validate after policy evaluation and log ingestion. Keep agents disabled until validation and any planned certificate work finish; installation is normally unnecessary for VM-only changes.' }
        if (-not $isReadOnly)
        {
            Write-Warning 'Before confirming, manually disable every agent on the selected VMs and wait for active jobs to finish. Confirm the deployment settings/KDBX and maintenance approval. The menu does not drain agents.'
        }
    }
    if ($arguments.RotateCredentials)
    {
        Write-Warning 'Match the flagged application IDs to this deployment first. Disable affected agents and wait for jobs to finish before confirming. Replacement affects all three application roles per selected environment; do not retire old credentials until dependents are updated and validated.'
    }
    if ($operation.Impact -and -not $isReadOnly)
    {
        Write-Warning $operation.Impact
        $phrase = if ($Id -eq 'remove') { 'REMOVE WORKERS' }
            elseif ($arguments.AllowDeallocate) { 'DEALLOCATE WORKERS' }
            elseif ($arguments.RotateCredentials) { 'ROTATE CERTIFICATES' }
            else { 'RUN' }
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
    Write-Host "Follow-up: $followUp" -ForegroundColor Yellow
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
            $color = if ($operation.Id -eq 'remove') { 'Red' } else { Get-M365DscAzureLabStatusColor -Status $status.Status }
            Write-Host ('  [{0,2}] {1,-16} {2,-16} {3}' -f ($index + 1), $operation.Id, "[$($status.Status)]", $operation.MenuLabel) -ForegroundColor $color
        }
        Write-Host "`n  [ 0] Exit     details <number/ID>     help     maintenance (rollout guide)"
        Write-Host '  Details are shown before execution; existing confirmations still apply.' -ForegroundColor DarkGray
        try
        {
            $selection = Read-M365DscValidatedInput -Prompt 'Operation' `
                -Rules 'ID/number or command' -Validate {
                    param($Value)
                    if ($Value -in 'help', '?', 'maintenance') { return }
                    $isDetails = $Value -match '^(?:details|d)\s+(.+)$'
                    $target = if ($isDetails) { $Matches[1] } else { $Value }
                    $number = 0
                    $minimum = if ($isDetails) { 1 } else { 0 }
                    if ($target -notin $operations.Id -and
                        (-not [int]::TryParse($target, [ref]$number) -or $number -lt $minimum -or $number -gt $operations.Count))
                    {
                        'Choose a displayed number/ID, details <number/ID>, help, maintenance, or 0.'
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
            $isMaintenance = $selection -eq 'maintenance'
            $detailsOnly = $selection -match '^(?:details|d)\s+(.+)$'
            if ($detailsOnly) { $selection = $Matches[1] }
            $number = 0
            if ([int]::TryParse($selection, [ref]$number))
            {
                if ($number -eq 0) { return }
                $selection = $operations[$number - 1].Id
            }
            if ($isHelp) { Show-M365DscAzureLabMenuHelp }
            elseif ($isMaintenance) { Show-M365DscAzureLabMaintenanceGuide }
            elseif ($detailsOnly)
            {
                $operation = $operations | Where-Object Id -EQ $selection
                Show-M365DscAzureLabOperationDetail -Operation $operation -Status $statuses[$selection] -IncludeImpact
            }
            else
            {
                Invoke-M365DscAzureLabOperation -Id $selection -ErrorAction Stop
                continue
            }
            $null = Read-M365DscValidatedInput -Prompt 'Back' -Rules 'Enter returns to menu.' -AllowEmpty -Validate {
                param($Value) if ($Value) { 'Press Enter, or q to return to the menu.' }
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
    }
}

Export-ModuleMember -Function Get-M365DscAzureLabOperation, Get-M365DscAzureLabStatus, Invoke-M365DscAzureLabOperation, Start-M365DscAzureLabMenu
