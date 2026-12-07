# Getting started with Azure-provisioned lab agents

Start with the [project glossary](Glossary.md): provisioning runs from the
[Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper); `LocalPath` identifies the separate workload checkout.

This guide sets up the workshop using Azure PowerShell and the Bicep template to create worker VMs in Azure. It does not use AutomatedLab. Use it instead of the AutomatedLab preparation and VM-creation steps in [GettingStarted.md](GettingStarted.md).

Azure DevOps agents on worker VMs run the workshop pipelines and apply DSC configuration to their corresponding tenants. Azure resources such as worker VMs, managed disks, NAT Gateway, and public IP incur charges while they exist.

## Prerequisites

- An Azure DevOps organization and a project where you can create pipelines, environments, and an agent pool.
- An Azure subscription and tenant for each environment you want to configure. You need sufficient permissions to create app registrations and grant tenant permissions, and to create the Azure resources and role assignments used by the agents.
- A Windows machine with PowerShell 7.6.10 or later and Git. The preparation and bootstrap scripts run from a fresh elevated PowerShell session.
- Permission to create a PAT for the Azure DevOps organization with the scopes needed to create projects and repositories, push code, and manage pipelines, environments, and agent pools. The bootstrap opens the PAT page for the configured organization and validates the token before saving it.
- The Bicep CLI when creating new worker VMs. Bootstrap checks PATH and common per-user install locations before using `winget`. If `winget` is unavailable, it downloads the official Windows release from `Azure/bicep` on GitHub, then verifies the CLI version.

## Azure lab management menu

From the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper), open the management menu:

```powershell
.\Start-Azure-Lab-Bootstrapper.ps1
```

Use an elevated PowerShell 7.6.10 or later terminal for **bootstrap** or **prep**; the management launcher never elevates privileges automatically. The management menu itself does not require restored workshop modules or Azure sign-in. Choose **bootstrap** for a first deployment or to resume its saved checkpoints. For an inventory without prompts or cloud access:

```powershell
.\Start-Azure-Lab-Bootstrapper.ps1 -ListOperations |
    Format-List Id, Category, Description, DependsOn, DependsOnAny, PrerequisiteNotes, FollowUp
```

The menu includes the full bootstrap, a read-only **status** report, standalone KDBX initialization, and numbered Azure operations: machine preparation, repository import, application registration, connection tests, Azure DevOps configuration, YAML previews, VM creation, agent setup, pipeline execution/cancellation/requeue, drift exercises, and worker start/stop/removal. Helper libraries are intentionally not executable menu entries. The app-registration operation is `10 Setup App Registrations.ps1`.

**kdbx-credentials** runs `lab/Azure/04 Setup Project Settings KDBX.ps1` to create or unlock the KDBX operator database and initialize project credentials. It reuses the configured database path (or the initializer's default), with passphrase and credential prompts inside the isolated child. KDBX is the only supported operator secret store.

The KDBX initializer saves the database path. Unlocking the database in this operation does not leave it unlocked in later child processes.

- The main menu is a compact, aligned overview: number, operation ID, status badge, and short label. Blank lines and headings separate setup, workers, pipelines, optional drift exercises, and shutdown. Detailed descriptions and script paths no longer repeat on every redraw.
- Select a displayed number or operation ID to run it. Use **details &lt;number/ID&gt;** (for example `details create` or `details 11`) to inspect an operation without running it. Details pause until Enter; cancelling the pause returns to the menu. **help** (or `?`) shows commands, the color legend, and safety notes. `0`, `q`, `quit`, or `exit` leaves the menu. Invalid entries offer Retry/Cancel.
- The order follows the standalone workflow: preparation, backend credentials, repository/app setup and validation, worker creation/start/agent setup, pipeline execution and recovery, drift previews and exercises, then shutdown and removal. Full **bootstrap** remains the first shortcut for complete setup. Use operation IDs for stable selections; displayed numbers can change.
- Every operation's **details** include a **Depends on** field listing direct prerequisites by operation ID; those operations' own prerequisites also apply. `+` means all listed prerequisites. Notes identify conditional steps such as starting stopped workers, deploying the Test baseline before applying drift, and needing a canceled run before requeue. A completed bootstrap can satisfy setup prerequisites. These are guidance, not live readiness checks: selecting an operation does not automatically run its dependencies.
- Details also show a yellow **Follow-up** field describing the remaining operations needed to finish setup, recover from changes, or return to service. For runnable scripts, details appear before input/confirmation, and the follow-up is repeated after successful execution. Long explanations wrap with aligned indentation. `->` means then; `OR` means choose an alternative, not run both. Skip unchanged completed setup stages; initial setup is most safely handled by **bootstrap**. These plans do not inspect live readiness or automatically execute additional operations.
- **Stable provisioning** here means working tenant application connections, delivered pipeline credentials, compiled pipeline YAML, and configured/running workers whose expected agents are Online with the correct environment capabilities. This does not require deploying DSC configuration or running every pipeline. Intentionally stopped/decommissioned workers are valid lifecycle end states, but are not pipeline-ready. Drift previews need no recovery; applied drift requires the same exercise's restore mode and rollback file, followed by verification.
- Colors now primarily describe **status**, matching the badges: **Green** = Complete; **Cyan** = Ready; **Yellow** = Blocked/Cancelled/Interrupted (review details); **Red** = Failed or destructive cleanup; **Magenta** = Running; **DarkGray** = Unknown/Not applicable. Removal remains explicitly labeled destructive and red regardless of its status. The full legend is available through **help**, rather than repeated above every menu. Details use yellow follow-up guidance and gray dependency/script information. Text labels remain readable without relying on color; existing change confirmations still apply.
- Operations run **one at a time**, in new profile-free PowerShell processes, with interactive secret-store and authentication prompts. The read-only **status** operation instead runs locally in the menu process and needs no restored dependencies or sign-in. No terminal restart is needed before or afterward. Child operations do not transfer in-memory credentials back to the parent.
- Execution uses only the explicit catalog of provisioning scripts in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper), never arbitrary command text or provisioning scripts from the workload checkout. Child working directories and restored dependency search paths are set to the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper).
- Environment-aware operations accept comma-separated environment names. Enter selects all configured environments, including YAML previews. Pipeline operations accept selected pipeline names. For **yaml**, **parallel**, and **sequential**, authenticate when prompted (and confirm a run operation first): the isolated script lists all available branches from the configured Azure DevOps workload repository. Choose a displayed number or an exact case-sensitive branch name; invalid input offers Retry/Cancel. They never infer a branch from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) or silently use `main`. Choose the branch configured by bootstrap (for example `ahmed/deltareport-2x`). The selected branch is displayed and used for every preview or queued run, including a deferred delta report. Cancelling branch selection requests no previews and queues nothing. Direct YAML-script calls can omit `EnvironmentName` to select all configured environments and omit `PipelineBranch` to use the same numbered branch selector; explicit arguments remain supported.
- Operations that change state display their impact and require `RUN`; worker removal requires `REMOVE WORKERS`, security maintenance requires `DEALLOCATE WORKERS`, and certificate replacement requires `ROTATE CERTIFICATES`. Enter at a confirmation cancels. Existing script confirmations remain in place. Drift exercises default to `WhatIf` previews and also offer explicit apply/restore modes with rollback-file selection.
- Errors are reported and return you to the menu without an automatic retry or rollback. Partial changes may remain. Select an operation again only after reviewing its error; the full bootstrap retains its existing checkpoint behavior. Ctrl+C interrupts execution; it does not undo changes.
- Preparation and full bootstrap can restore/install their own prerequisites. Other operations require restored dependencies and their normal prerequisite stages. The launcher does not automatically provision missing resources. Standalone operations use the saved secret backend. Advanced script-specific options (for example bootstrap `-Restart` or pipeline timeouts) remain available by invoking the underlying scripts directly.

The full bootstrap retains its existing private logs. The menu does not create transcripts or persist entered credentials.

### Guided maintenance from the menu

Launch `.\Start-Azure-Lab-Bootstrapper.ps1` and enter **maintenance** for the
rollout guide. It explains deployment selection, manually draining agents,
security changes, optional certificate replacement, dependent updates and
returning to service. Each operation is selected separately; the guide runs
nothing automatically.

1. Verify the deployment's project/Azure settings and bound KDBX. Different
   deployments such as DSC and DSC79 require their own matching settings and
   database; changing only `ProjectName` is not a deployment switch.
2. In Azure DevOps agent pools, manually disable **all** agents on the selected
   VMs and wait for active jobs to finish. The menu does not drain or cancel jobs.
3. Select **worker-security**, choose environments (Enter means all configured),
   then **preview** (the default). Review the targets before making changes.
4. Select **worker-security** again: **apply** grants no downtime permission;
   **maintenance** allows required deallocation and requires
   `DEALLOCATE WORKERS` during an approved maintenance window.
5. Select **worker-security -> validate** after policy evaluation and log
   ingestion. This is read-only and requires no write confirmation. A successful
   deployment or preview is not a compliance result.
6. If certificate replacement is needed for these specific applications, select
   **apps -> rotate**, then confirm `ROTATE CERTIFICATES`. Enter in the
   application-mode prompt defaults to ordinary **setup**, not replacement.
   Replacement affects all three application roles in each selected environment.
7. After replacement, select **connections -> devops -> agents ->
   pipeline-creds -> yaml**. Agent setup can update software/restart services.
   **pipeline-creds -> guide** (default) explains native delivery without reading
   secrets. **publish** updates protected adapted delivery only with
   `CustomizeWorkload: true`, requires `RUN`, and asks whether to include the LCM
   certificate (default no). Do not enable customization merely to run it.
8. Once changes and validation finish, verify agents Online, manually re-enable
   them, and validate dependent authentication/workflows. VM-only maintenance
   normally needs no agent reinstallation. Keep agents drained through any
   planned certificate updates. Retire only exact superseded Entra credentials
   after dependent checks pass, through the approved change process.

Credential retirement, native credential delivery, agent availability toggles,
and S360/AzTS actions remain manual and are identified in the guide. Never use
push/reapply as a harmless authentication test; those pipelines can change tenants.

### Worker security baseline and existing-VM remediation

New VMs use encryption at host and both system-assigned and user-assigned managed
identities. The existing user-assigned identity remains available to the DSC
workload. VM provisioning also deploys the security resources below, independently
of `CustomizeWorkload`, without changing the workload repository:

- One dedicated, key-authentication-disabled Log Analytics workspace per lab
  resource group, with 30-day retention and consumption-based ingestion charges.
- A DCR selecting Windows Security **Audit Success and Audit Failure** events,
  routed to the workspace's `Event` table, its VM association, and the
  `AzureMonitorWindowsAgent` extension using the VM's system-assigned identity.
- The built-in Windows Guest Configuration deployment policy
  `385f5831-96d4-41db-9a3c-cd3af78aaae6`, assigned to the VM, plus a remediation
  task. Policy deploys `Microsoft.GuestConfiguration/ConfigurationforWindows`;
  the template does not bypass policy by deploying that extension directly.
  The assignment identity receives the built-in policy's required Contributor
  role at the lab resource-group scope so it can deploy remediation templates.
  The operator needs policy-assignment and role-assignment permissions in addition
  to VM/deployment permissions.

The **worker-security** menu operation under **Workers** offers preview (default),
apply, maintenance and validate modes for existing configured workers.
It preserves assigned user identities and other VM
security-profile settings. Missing host encryption blocks changes unless the VM
is already deallocated or maintenance was explicitly authorized. It checks the
size's `EncryptionAtHostSupported` capability before maintenance. When enabling
host encryption, it checks/registers the subscription's
`Microsoft.Compute/EncryptionAtHost` feature and refreshes the Compute provider
registration before deallocation or VM updates. Registration uses the same
bounded wait as new-VM deployment recovery. Provider readiness requires all
returned resource-type entries to report `Registered`. Missing permissions or registration
that remains pending stops the operation before downtime; review the reported
state, resolve permissions or required Azure approval, and rerun. Preview and
validation do not register features. Azure Disk Encryption conflicts, unsupported
disks/sizes, and organizational policy denials remain explicit Azure errors; do
not bypass them.

```powershell
# Select only the intended deployment/environment. No live changes:
& '.\lab\Azure\32 Configure Worker Security.ps1' -EnvironmentName Dev -WhatIf

# After draining agents and approving a maintenance window:
& '.\lab\Azure\32 Configure Worker Security.ps1' -EnvironmentName Dev -AllowDeallocate

# After policy remediation and ingestion have completed:
& '.\lab\Azure\32 Configure Worker Security.ps1' -EnvironmentName Dev -ValidateOnly
```

Maintenance deallocates only when encryption needs changing and
`-AllowDeallocate` was supplied. A VM that was running is restarted after the VM
update, including on update failure; review explicit errors before retrying.
Previously stopped/deallocated VMs are not started implicitly by the security
operation. Start them and rerun to install extensions. Bicep template validation
runs before deallocation. `-WhatIf` is a no-change preview, not a policy or
compliance scan.

Validation requires host encryption, system identity, healthy Guest Configuration
and AMA extensions, a **Compliant** policy result, the security DCR's audit-event
selection and routing, and at least one Security event ingested for that VM in
the preceding hour. It returns timestamped, non-secret evidence. Missing data,
permissions, policy evaluation or ingestion delays fail validation explicitly.
It does not generate synthetic security events or change Windows audit policy;
ensure the guest OS produces the required success/failure audit events.
Workspace-query permission is required for the validating operator.

Existing saved bootstrap checkpoints do not automatically rerun completed VM
stages. Run **worker-security** explicitly for existing deployments; this includes
deployments selected through their own project settings/KDBX, not every VM in a
subscription. Re-run after initial policy RBAC propagation if remediation fails.
Production changes must use the organization's approved safe deployment system;
these interactive lab operations do not implement EV2 or grant a production
change exemption.

Save validation evidence with the applicable S360 findings and perform the
on-demand AzTS scan. A deployed template is not proof of control closure.
S360 can take up to 72 hours to reflect successful remediation.

### Bootstrap status and readiness

Every operation has a status badge, refreshed whenever the menu is redrawn.
Choose **status** to report all operations using this checkout's current deployment
checkpoint automatically. Normal use never lists historical hash-named files.
The report never provisions, retries, restores dependencies, authenticates, or
unlocks KDBX. One-time legacy adoption saves a local selection binding; ordinary
status reads do not modify checkpoints or bindings.

Row and status-detail colors follow this legend (destructive removal is always red):

| Badge | Color | Meaning |
| --- | --- | --- |
| Complete | Green | The mapped bootstrap phase has a saved completion marker. |
| Ready | Cyan | No unmet **recorded** standalone prerequisites; runtime requirements in the dependency notes still apply. |
| Blocked | Yellow | Named prerequisites lack completion records. |
| Failed | Red | An explicit bootstrap failure was saved; inspect its log before retrying. |
| Running | Magenta | The recorded bootstrap PID and process start time still match. |
| Interrupted | Yellow | The recorded bootstrap process ended without a final outcome. Review possible partial changes before retrying. |
| Cancelled | Yellow | An explicit operator cancellation, not failure. |
| Unknown | DarkGray | Checkpoint/deployment selection or the recorded outcome cannot be established. |

These are **checkpoint evidence, not live resource health checks**. Complete does
not prove that workers are still running, agents are Online, credentials remain
valid, or resources still exist after standalone stop/removal or external changes.
Ready does not verify elevation, authentication, installed tools, active/canceled
pipeline runs, or a deployed drift baseline. Do not equate either badge with stable
provisioning without the operational checks described above.

Full **bootstrap** summarizes all 11 resumable phases, including import verification,
dependency/configuration synchronization and build initialization, not just the
visible standalone operations. It orchestrates its own dependencies, so pending
work can be Ready even when individual standalone operations are Blocked.
**devops** and **yaml** share one composite bootstrap checkpoint, which includes
credential publication and YAML previews. A composite failure does not identify
which sub-operation failed; consult the bootstrap log. Standalone actions do not
set these aggregate completion markers, especially when run for only some
environments. Repeatable pipeline, lifecycle and exercise operations report
dependency readiness rather than historical completion.

### One current checkpoint per deployment

The deployment ID depends on the KDBX deployment identity
and the Azure DevOps organization/project/repository. Mutable settings such
as checkout/clone paths, Git identity, upstream URL, pool, VM sizing, and tenant
workload configuration do not create a new deployment ID.

Local checkpoint storage under
`%LOCALAPPDATA%\Microsoft365DscWorkshop\AzureLabBootstrap` contains:

- `deployments\<deploymentId>\current.json`: one current checkpoint, overwritten
  as stages progress rather than creating a new snapshot after each operation.
- `bindings\<checkoutHash>.json`: remembers this checkout's active deployment
  across PowerShell sessions, so status does not choose the newest file globally.
- `deployments\<deploymentId>\archive`: preserved current-checkpoint copies when
  `-Restart` deliberately starts the deployment over.
- `archive\legacy`: the exact legacy checkpoint moved here only after its migrated
  current checkpoint and active binding have been saved successfully.

Bootstrap compares separate configuration-group hashes and invalidates affected
completion and failure markers. For example, Git identity changes recheck local
preparation; worker sizing/count changes recheck VM creation and agent setup;
pool changes also recheck DevOps configuration; tenant changes recheck tenant
applications/connections and their pipeline/worker consumers. Unrelated successful
stages remain complete. Checkout/clone or upstream changes recheck import/local
setup, DevOps and agents, retaining successful tenant and VM provisioning.
An exclusive deployment lease prevents concurrent bootstrap writers.

When public YAML changes after a run, the offline report shows Unknown rather than
displaying stale completion or asking you to select another historical checkpoint.
Run bootstrap to validate the deployment identity and reconcile affected phases.
This still does not unlock encrypted storage during status reads or check live
resource health. Missing/corrupt current checkpoints or bindings are reported
explicitly; older progress is never silently substituted.

On the next bootstrap, an old root-level checkpoint whose full fingerprint exactly
matches the validated configuration is migrated automatically. No newest-file
guessing is used. Alternatively, with no active binding, **status** offers a
**one-time legacy adoption**, identified by saved time, phase count and last phase
rather than a menu of opaque paths. Choose only progress known to belong to the
deployment. The choice persists across sessions, while authenticated bootstrap
still verifies its exact legacy identity before resuming; a mismatched choice
cannot make bootstrap skip another deployment's work. Other legacy files and
other deployments are preserved, not automatically deleted.

Legacy in-progress markers alone never imply Failed, and legacy credential
checkpoints cannot identify the selected backend. Reading an old schema applies
existing invalidations in memory. Newly saved checkpoints retain per-stage
outcomes/process identity and configuration hashes, not credentials or exception
text. Revision/branch/credential invalidation remains part of bootstrap resume.

For scriptable output without opening the menu:

```powershell
& '.\lab\Get Azure Lab Status.ps1' |
    Format-Table Id, Status, Reason -Wrap

# Explicitly inspect a known legacy or otherwise ambiguous checkpoint:
& '.\lab\Get Azure Lab Status.ps1' -CheckpointPath 'C:\path\to\checkpoint.json'

# Adopt known legacy progress once if no active deployment is bound:
& '.\lab\Get Azure Lab Status.ps1' -SelectCheckpoint
```

### Standalone KDBX credential follow-up

The standalone **devops** operation configures pipelines but does not publish KDBX
pipeline credentials. Before **yaml**, publish them with the operator-side script,
using your configured environment names:

```powershell
& '.\lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1' -EnvironmentName Dev,Test
```

This is not a separate numbered menu operation. Full **bootstrap** includes this
publication and YAML validation in its Azure DevOps stage. If credentials change
after a completed bootstrap, explicitly republish and validate them: resuming
completed checkpoints alone does not guarantee those stages run again.
After **requeue**, monitor replacement runs in Azure DevOps; queuing a run is not
confirmation that it completed successfully.

## Automated bootstrap

`lab/Start Azure Lab.ps1` uses KDBX only and does not prompt for a backend. It saves `SecretStorage: Kdbx` in `source/Global/ProjectSettings.yml` for standalone scripts. The optional compatibility argument accepts only `-SecretBackend Kdbx`. Automated Key Vault provisioning, access, role assignment, and private-endpoint networking have been removed; existing vaults are not modified or deleted.

The KDBX operator database keeps credentials and portable PFX certificates encrypted, defaulting to the Git-ignored `.local\Secrets\operator.kdbx` in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper). Custom external paths remain supported. Jobs receive authorized Azure DevOps Secure Files and secret variables, never the KDBX operator database or its passphrase. See [secret storage setup and recovery](SecretStorage.md). The separate [manual App setup walkthrough](temp/GettingStarted%20App.md) is unchanged.

Bootstrap imports [Microsoft365Dsc](Glossary.md#microsoft365dsc) into the Azure DevOps workload repository and synchronizes the workload checkout. Provisioning always runs from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper), including uncommitted script edits; provisioning changes do not need publishing to [Microsoft365Dsc](Glossary.md#microsoft365dsc) first. Start from a fresh elevated PowerShell 7 session; loaded Az.Accounts assemblies are rejected before setup.

### Repository ownership

See [provisioning/workload architecture and contract v1](Architecture.md) for the
configuration interface and legacy-repository compatibility. Existing file paths
and the configured upstream repository URL remain supported. An imported repository
without `M365Dsc.Workload.json` uses the legacy flat-layout adapter; one declaring
v1 owns its runtime assets and can place its workload at the root or in a nested
component directory.

| Content or operation | Authoritative checkout |
| --- | --- |
| Bootstrap, preparation, tenant applications, connection tests, VM creation, and agent installation | [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) from which `lab/Start Azure Lab.ps1` was launched. |
| Provisioning helpers, Bicep templates, secret-backend tooling, dependency versions, and local `azureinit` build | [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper). |
| Provisioning `ProjectSettings.yml` and `Azure.yml` | [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper); tenant YAML contains only names, workload flags and identity names. Discovered identifiers stay in encrypted KDBX records. |
| Pipeline YAML, templates, DSC configuration, and pipeline runtime dependencies | [Microsoft365Dsc](Glossary.md#microsoft365dsc) at `GitHubRepositoryUrl`, imported into the Azure DevOps workload repository and synchronized through the workload checkout at `LocalPath`. |
| Shared credential initialization and native build hooks | Wired only when operator `CustomizeWorkload: true`; otherwise the workload's own assets and credential mechanism are unchanged. |
| Public configuration commits versus other customizations | Configuration values are always populated and published to Azure DevOps. Other workflow/runtime adaptations require `CustomizeWorkload: true`. |

Bootstrap does not execute workload scripts or provisioning scripts from the workload checkout, copy provisioning dependencies into it, or require identical dependency manifests between repositories. Pipeline jobs restore DSC workload dependencies in their pipeline workspace. The workload checkout may contain provisioning script copies, but bootstrap does not use them. The DSC workload's required pipeline entry points must exist.

**Configuration is always populated.** On import and setup, public operator settings and available non-secret KDBX metadata fill matching values in the workload's existing `ProjectSettings.yml` and `Azure.yml`. Original schemas, comments, ordering, indentation, quotes, line endings, and UTF-8 BOM choice are retained. Identities match by `Name`, with an unambiguous single rename supported. Public operator settings remain authoritative in operator YAML; KDBX supplies discovered identifiers rather than another settings snapshot. Live PATs, passwords and application secrets retain placeholders and are never committed.

**Default: configuration-only publication.** Set `CustomizeWorkload: false` in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)'s `ProjectSettings.yml`, or omit it. The flag does not disable configuration filling. It prevents injected runtime assets, compatibility fixes, workflow rewrites, dependency changes, and adapted credential delivery. Only the two workload YAML files may differ from the selected upstream revision; staged changes and other code edits or untracked files are rejected. Configuration commits are allowed and can merge with later upstream updates; conflicts stop without a reset or force-push. Existing code adaptations are not automatically reverted.

**Optional adaptations:** set `CustomizeWorkload: true` to enable compatibility fixes, shared runtime/credential assets, environment/pool default rewrites, protected credential delivery, and adapted YAML previews. In either mode, the destination uses operator `OrganizationName`, `ProjectName`, `RepositoryName`, and `LocalPath`. Missing files without a Git template use the legacy public operator files or contract v1 `ProjectName`/name-only initialization.

Previous bootstrap copies can recover the original workload template before filling values in either mode. Older copies without optional `GithubLocalPath` or `CustomizeWorkload` are recognized; incompatible custom schemas are rejected. KDBX tenant/subscription IDs, application IDs, and thumbprints fill only existing fields. Missing or mismatched metadata is reported and not used. The operator's `Azure.yml` remains name-only.

Set `GithubLocalPath` for a separate local checkout of [Microsoft365Dsc](Glossary.md#microsoft365dsc) from `GitHubRepositoryUrl`. Import refreshes it on the selected branch and always fills public configuration values; setup refreshes identifiers after registration. Paths must not overlap the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) or `LocalPath`; reparse points and mismatched remotes are rejected. Relative paths resolve from the operator root. Omitting this setting retains Azure DevOps-only checkout behavior.

The GitHub source checkout is local-only: source updates must fast-forward and bootstrap never pushes it to GitHub. Public edits remain unstaged and uncommitted in both modes. The KDBX database and live secrets are never copied there.

To verify configuration-only publication, choose `import` or resume `bootstrap` without `-Restart`. Check `git -C '<LocalPath>' diff --name-only refs/bootstrap/github-selected`: only the two workload YAML paths may differ, using the workload-root prefix when applicable. Compare their values against the configured public settings and stored identifiers; credential placeholders must remain. The Azure DevOps branch must match local `HEAD`, and its checkout must be clean after publication. The optional GitHub checkout keeps its public edits uncommitted. `import` performs publication, not a read-only preview.

Changing customization mode, pending target YAML edits, or changed KDBX contents re-enables phase 11 while preserving successful tenant, VM, and agent work. Configuration is refreshed in both modes; adapted protected delivery runs only with customization enabled. Checkpoint hashes never contain database contents or credentials.

Edit provisioning settings in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper), not the workload checkout. Its `Azure.yml` contains only `AzTenantName`, `HasSharePointOnline`, `HasExchangeOnline`, and `Identities` entries containing only `Name`. The KDBX operator database supplies credentials and discovered identifiers through hydration; identifiers are never written back into the operator's public YAML. Legacy operator YAML identifiers migrate into encrypted KDBX records on initialization; conflicting identifiers stop explicitly. Existing workload identifier fields may be populated as described above. Workers receive authorized, environment-scoped secret variables and Secure Files. Bootstrap does not copy the KDBX database or its passphrase into the target repository or onto workers.

Only customization mode migrates existing KDBX definition paths and performs adapted YAML previews after protected delivery. Configuration-only mode retains upstream entry points and their existing native credential requirements. Resume without `-Restart` to retain completed tenant, VM, and agent work.

### Pipeline branch selection

During phase 04, every bootstrap run lists all branches advertised by [Microsoft365Dsc](Glossary.md#microsoft365dsc) configured in `ProjectSettings.yml`. Enter a workload branch's displayed number or its exact name. Press Enter to reuse the current workload checkout branch when it still exists in [Microsoft365Dsc](Glossary.md#microsoft365dsc); for a new workload checkout, or a removed branch, Enter selects [Microsoft365Dsc](Glossary.md#microsoft365dsc)'s default branch. Invalid input is reported and prompted again rather than silently selecting a branch.

The selected branch is synchronized into Azure DevOps and checked out at `LocalPath`. A missing Azure DevOps branch is created from GitHub, then its public configuration values are filled and published. Existing configuration commits are retained; with customization disabled, other code differences from upstream are rejected. Commits from the previously checked-out branch are not merged into another selection. Conflicts stop without a force-push.

Project setup creates YAML pipelines on the selected branch and updates existing matching pipelines' default branch to `refs/heads/<selected-branch>`. Existing YAML paths, definition settings, and secret sources are retained. The repository-wide default branch and YAML CI/PR trigger filters are not changed. A branch change repeats pipeline verification and Azure DevOps configuration/secret delivery, not completed tenant, VM, or agent provisioning.

Standalone parallel and sequential runners use the same numbered Azure DevOps branch selector. The list comes from the live configured repository, not GitHub or locally cached development branches. To skip that prompt, pass `-PipelineBranch 'feature/pipelines'` when invoking either script directly; the runner verifies that the exact branch exists in the configured repository before queueing anything. This queues the branch's pushed Azure DevOps version; it does not switch checkouts, synchronize GitHub, publish configuration, or include local edits. Changing pipeline defaults alone does not override the explicit branch sent by these runners. `-WhatIf` remains offline: it neither authenticates nor discovers or validates hosted branches.

Both runners use `OrganizationName`, `ProjectName`, and `RepositoryName` from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)'s `ProjectSettings.yml` to identify the Azure DevOps workload repository. Before queueing any runs, they verify that every selected pipeline is a YAML pipeline bound to that repository and display the verified repository. Missing or mismatched repositories stop the entire selection without queueing anything. `LocalPath` identifies the workload checkout used for synchronization and publication; it is not the runner's working directory or a provisioning-script source. `GitHubRepositoryUrl` identifies [Microsoft365Dsc](Glossary.md#microsoft365dsc), not the Azure DevOps workload repository. Provisioning helpers and credentials remain in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper); workload scripts execute the verified hosted revision and workload branch in the pipeline workspace.

If pipeline creation succeeds but response verification stops setup, the pipeline
may already exist. Rerunning bootstrap reuses the matching definition and checks
its selected branch; do not delete the project just to retry verification.
Completed tenant registration and connection-test checkpoints are retained.

If the existing Azure DevOps repository was imported from another GitHub source,
already contains unrelated content, or has a failed import, the import stage offers:

1. Enter a different, unused Azure DevOps **project** name and keep the old project.
2. Keep the base project name and append a randomly selected, unused **two-digit
   suffix (00-99)**. Colliding suffixes are skipped; exhaustion returns to the menu.
3. Delete the entire existing Azure DevOps project and recreate it. This removes
   all its repositories, pipelines, boards, and artifacts, not just the conflicting
   repository. The runner must type `DELETE <organization>/<project>` exactly.
4. Cancel (also the Enter default).

Every recovery option asks for a fresh workload checkout directory, preserving the
old workload checkout and its commits. The selected `ProjectName` and `LocalPath` are saved
in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)'s `source/Global/ProjectSettings.yml`; the repository name and
selected GitHub branch stay unchanged. Bootstrap refreshes its configuration and
starts a checkpoint for that identity, rechecking provisioning rather than
skipping work completed for the previous configuration. Existing Azure resources
are not deleted. A matching,
successful existing import is still reused without prompting.

The standalone import script also displays the branch menu. For explicit, noninteractive selection, it accepts `-Branch` and validates the name against the advertised GitHub branches:

```powershell
& '.\lab\Azure\05 Import GitHub Repository.ps1' -Branch 'feature/pipelines'
```

```powershell
# Initialize or unlock KDBX:
& '.\lab\Start Azure Lab.ps1'
# Optional custom KDBX location:
& '.\lab\Start Azure Lab.ps1' -SecretStorePath 'C:\PrivateWorkshop\Secrets\operator.kdbx'
```

Interactive lab prompts display their validation rules before reading a value.
If a value is invalid, the prompt explains why and offers **1 / Retry** (Enter)
or **2 / Cancel**. Text prompts also accept `q`, `quit`, or `exit`; secure prompts
can be cancelled with Ctrl+C or the retry menu. Cancelling stops bootstrap cleanly
with **Cancelled**, retains completed checkpoints, and releases the KDBX operator database.
An invalid VM password does not repeat an already validated PAT prompt. Validated
credentials are saved individually in KDBX, so cancelling the worker-password
prompt also keeps the PAT for the next run. The selected KDBX path is remembered
as `SecretStorePath` in project YAML; choosing a fresh database still collects
fresh credentials rather than copying them from another database.
Explicit noninteractive arguments, invalid YAML configuration, and unrelated
provisioning errors still stop with actionable errors rather than being hidden
in input retry loops. Authentication-provider dialogs retain their own controls.

The credential bootstrap can also be run separately with `lab/Azure/04 Setup Project Settings KDBX.ps1`. Run it before import so the PAT and build-agent password are already saved in the KDBX operator database. The import stage loads the PAT from the KDBX operator database, imports [Microsoft365Dsc](Glossary.md#microsoft365dsc) into the Azure DevOps workload repository, and creates the workload checkout without continuing to tenant or worker VM setup. Restore the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) dependencies first:

```powershell
pwsh -NoLogo -NoProfile -File .\Resolve-Dependency.ps1 -UsePSResourceGet -WithYAML
& '.\lab\Azure\04 Setup Project Settings KDBX.ps1'
& '.\lab\Azure\05 Import GitHub Repository.ps1'
```

The bootstrap restores dependencies by running `Resolve-Dependency.ps1` directly in a fresh PowerShell process. This avoids loading the YAML parser through `build.ps1` before the restore. If `PowerShell-Yaml` is already installed in `output/RequiredModules`, the bootstrap reuses it rather than replacing files that another open PowerShell session may have loaded. To refresh it manually, close all sessions using the module and rerun the dependency command with `-WithYAML`.

All 13 bootstrap phases print a numbered heading, an `Intent` describing the expected work, a start timestamp, and a finish timestamp with `Completed`, `Failed`, or `Skipped` status and elapsed seconds. Each phase closes with a `Result` describing its outcome. Durations use a monotonic stopwatch, include checkpoint/dependency work, and are reported even when a phase fails or is skipped on resume. Timestamps include the local UTC offset.

The terminal shows phase summaries, environment milestones, authentication instructions, actionable warnings, and errors. Routine script/build output, Git progress, module-import chatter, and troubleshooting details are written to a per-run UTF-8 log under `%LOCALAPPDATA%\Microsoft365DscWorkshop\AzureLabBootstrap\Logs`; its exact path is printed at startup and completion. The log file is readable only by the current Windows user and SYSTEM. Treat logs as private operational data, do not commit them, and remove old logs manually when no longer needed.

Secure input prompts remain interactive in both the bootstrap and its child PowerShell processes. Prompt responses are not captured in the detailed log; device-login codes in recognized sign-in instructions are omitted from it. Warnings about unapproved module verbs and obsolete TFS support are retained only in the detailed log. Other warnings remain visible. Failed scripts retain their terminating error and do not mark the phase complete.

Environment-specific operations print `[Environment: Dev]`-style context headers with the current operation and tenant domain. Once discovered, tenant ID and subscription ID are included. Headers identify environment switches during credential access, application registration, connection tests, VM provisioning, agent setup, and worker lifecycle operations. Initial configuration validation also lists each environment's tenant and enabled workloads. These messages never print PATs, passwords, application secrets, or certificate material.

Interactive Azure lab tenant sign-in uses device code (`Connect-AzAccount -UseDeviceAuthentication`). Open the URL displayed in the terminal, enter the displayed code, and sign in to the requested tenant; the PowerShell process does not launch an authentication browser window. Fresh sign-ins, expired-session reauthentication, Azure MFA claims challenges, and the Azure Policy audit's interactive sign-in use this flow. Device code does not bypass MFA, consent, or Conditional Access: if the tenant blocks it, authentication fails explicitly without falling back to browser/WAM login.

Sign-in is reused per tenant. Before authenticating, the helper disables WAM for the current process, so preparation does not switch authentication modes after the first sign-in. The lab saves named `M365DscWorkshop-<tenant>` user contexts through Az.Accounts' standard current-user context/token cache, so isolated PowerShell processes can reuse the same authenticated session and selected subscription. It validates the cached token and tenant domain before reuse, and does not reuse service-principal contexts for interactive administrator work. Graph and delegated Exchange Online connections use tokens from that Azure session rather than starting separate credential prompts. Certificate, application-secret, and managed-identity authentication remain noninteractive and unchanged. Lab service disconnects retain the Azure sign-in; calling `Disconnect-M365Dsc` without `-KeepAzureContext` still explicitly signs out. No administrator password or custom token file is created. An explicitly reported interactive-authentication requirement triggers a fresh device-code sign-in, while unrelated token/network failures stop the operation.

Updates to the lab's named Azure contexts do not require overwrite confirmation. The `-EnvironmentName` array filter remains separate from each scalar environment name used for app registration, logging, and KDBX metadata loading.

Preparation errors are terminating: bootstrap will not mark the machine-preparation phase complete or continue to dependency restoration if the preparation script detects a loaded Az.Accounts assembly or another failure.

The [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) Azure build initialization runs the dedicated `azureinit` workflow in a separate no-profile PowerShell process. It loads [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned configuration and Azure build settings without reusing loaded YAML/Datum modules or running the shared `init` workflow, which also performs AutomatedLab-specific initialization. Before tenant or DevOps changes, the bootstrap imports the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)'s pinned Az.Compute module. A failed build or module import leaves initialization incomplete and prevents later stages from running.

Before creating or adopting VM resources in each environment, VM provisioning verifies `Microsoft.Compute`, `Microsoft.Network`, and `Microsoft.ManagedIdentity` registration in that environment's subscription. Already registered providers are left unchanged; missing registrations are requested and polled every five seconds for up to 60 probes (about five minutes). Registration already in progress is awaited without another request. Progress and the subscription ID remain visible in the terminal. Permission errors or a registration timeout stop provisioning before VM resources are touched.

Resource-provider registration and feature registration are distinct. During VM template deployment, the script catches `SubscriptionNotRegisteredForFeature`, requests registration of the exact feature named by Azure (for example, `Microsoft.Network/AllowBringYourOwnPublicIpAddress`), and waits for `Registered` for up to 60 probes, five seconds apart. It then refreshes the corresponding provider registration and retries the same deployment once. Already registering or approval-pending features are awaited without duplicate requests. Deployment errors naming an unregistered provider namespace also trigger a provider refresh and one retry. This template requests ordinary public IPs, not bring-your-own public IPs, but Azure can still report that feature as required.

Registration errors with no identifiable feature/provider, authorization failures, and unrelated deployment failures remain terminal. Feature registration may require Microsoft approval: a timeout reports the last state and advises Azure Support rather than provisioning without the feature or waiting indefinitely. After approval, rerun bootstrap. If the retry still fails, inspect the failed Azure deployment operations and contact Azure Support; automatic registration cannot override subscription restrictions.

Managed-identity assignment verifies the active Azure tenant and subscription for each environment before accessing resources. Identity lookup and creation use the existing `Az.Resources` ARM cmdlets instead of the pinned AutoRest managed-identity cmdlets, whose `DefaultProfile` parameter is nonfunctional. The returned identity resource ID must match the selected subscription, resource group, and identity name before assignment. This avoids depending on that module's authentication handling across tenant switches; authorization failures remain terminal.

After a failure, rerun `lab/Start Azure Lab.ps1` to resume automatically. Successful checkpoints are retained even after a fully completed run. A new GitHub commit no longer repeats successful application registration or other cloud provisioning just because code changed.

| Phase | Behavior on resume with the same deployment configuration |
| --- | --- |
| 01 - Source dependencies | Check required installed versions; skip restoration when satisfied (unless `-ForceDependencyRestore`). |
| 02 - Configuration | Always validate settings and unlock the secret store; these are required in each new session. |
| 03 - Credential storage | Skip if successful. |
| 04 - Repository synchronization | Always list GitHub branches, prompt for a selection, and synchronize the selected branch. |
| 05 - Import verification | Always check the selected pipeline entry points; no imported provisioning scripts are required. |
| 06 - Machine preparation | Skip if successful; repeat after a development revision change. |
| 07 - Pipeline configuration | Always copy public configuration from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) into the workload checkout. |
| 08 - Development build initialization | Skip if successful; repeat after a development revision change, including tracked uncommitted provisioning/build edits. Required module imports still occur in each new session. |
| 09 - Tenant application registration | Skip if successful, including after a repository revision change. |
| 10 - Application connection tests | Skip if successful, including after a repository revision change. Later operations still establish their own connections. |
| 11 - Azure DevOps and pipeline secret delivery | Skip when unchanged; repeat for a selected-branch change, pending public configuration changes, or changed shared credential assets/encrypted KDBX contents. |
| 12 - VM provisioning | Skip if successful, including after a repository revision change. |
| 13 - Agent configuration | Skip if successful, including after a repository revision change. |

If an older checkpoint has no recorded revision, local setup (phases 06-08) is revalidated while successful cloud provisioning remains completed. Checkpoints track the development revision, not the imported pipeline revision. Checkpoints are completion records, not continuous cloud drift or credential-expiration checks. To apply changed provisioning code to already completed cloud phases, deliberately use `-Restart`; ordinary bug fixes still reach failed or pending phases without repeating successful ones.

Checkpoint data is stored under the current user's local application data with one current checkpoint per stable deployment ID and a checkout-to-deployment binding (see above). It does not contain tenant IDs, subscription IDs, or credentials. Mutable configuration changes invalidate affected stages in the same deployment instead of creating additional identity files. Selecting another project/backend/store deployment retains the previous deployment separately. Use `-Restart` to archive current progress and start over; it does not force package refresh. Use `-ForceDependencyRestore` only when installed dependency packages need to be refreshed. Restarting from scratch may repeat previously completed tenant or DevOps operations. A stage interrupted mid-operation is retried from its beginning, so its underlying operation may have partially completed before the failure. Completion markers already discarded by an earlier bootstrap version cannot be recovered automatically.

When resuming from a checkpoint created before repository separation, local preparation/build setup and Azure DevOps configuration are retried once using [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned code. Completed tenant application, connection, VM, and agent phases are preserved.

Before running it:

- Review the non-secret settings in `ProjectSettings.yml`, including `OrganizationName`, `ProjectName`, `RepositoryName`, `GitHubRepositoryUrl`, `LocalPath`, optional `GithubLocalPath`, and `SecretStorePath`. Omit the PAT and password fields from public YAML; credentials are loaded in memory from KDBX. Update the agent pool and VM sizing settings as needed.
- Configure the tenant domain and service flags for each environment in `Azure.yml`. Tenant/subscription IDs and application credentials are discovered during sign-in and stored in KDBX.
- Publish pipeline changes to the workload branch in [Microsoft365Dsc](Glossary.md#microsoft365dsc); provisioning changes can run directly from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper). The initial import into the Azure DevOps workload repository is a snapshot; subsequent runs integrate the workload branch into the workload checkout, then push the result to the Azure DevOps workload repository without force. Updates fast-forward when possible; otherwise a merge preserves local commits on that branch, including pipeline customizations committed by project setup. [Microsoft365Dsc](Glossary.md#microsoft365dsc) is not modified. The provisioning script for repository import can also synchronize content without continuing to other provisioning operations. This is provisioning-time synchronization, not a background webhook: a push to [Microsoft365Dsc](Glossary.md#microsoft365dsc) does not update the Azure DevOps workload repository until the script runs. Only the selected workload branch is synchronized; other branches and tags are not mirrored or deleted.
- Keep tenant and project-specific settings in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper). Import synchronization preserves public configuration in the workload checkout during Git updates; bootstrap then refreshes its YAML copies from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper). Synchronization refuses staged changes, other tracked local edits, and non-fast-forward Azure DevOps pushes. Commit or stash conflicting workload checkout edits before retrying; do not force-push over Azure DevOps changes. If [Microsoft365Dsc](Glossary.md#microsoft365dsc) updates conflict with local commits, the merge is aborted, local commits and configuration are retained, and the Azure DevOps workload repository is unchanged. Resolve those conflicts manually in the workload checkout before retrying. A rejected push leaves successfully integrated commits local for retry. Untracked files are retained, and Git stops if an update would overwrite them. The workload checkout switches to the selected workload branch without discarding the previous branch's commits. The project PAT needs Azure DevOps Code read/write permission and permission to contribute to the selected branch; branch policies can reject direct synchronization pushes.

The project PAT and build-agent password are stored in KDBX, not written back to `ProjectSettings.yml`. Run elevated PowerShell 7 from the updated workshop checkout; repository synchronization uses the PAT from KDBX:

```powershell
& '.\lab\Start Azure Lab.ps1'
```

Tenant administrator sign-in and consent remain interactive during app registration. Bootstrap does not queue the DSC push pipeline; review and run tenant-changing pipelines explicitly.

To start or stop existing workers, run `lab/Azure/88 Start Workers.ps1` or `lab/Azure/89 Stop Workers.ps1` from PowerShell 7 in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) (optionally with `-EnvironmentName Test`). Both scripts automatically run in a new profile-free child process and return to your existing terminal when finished; no manual terminal restart is needed before or after a run. Loaded modules and session variables in your terminal are left unchanged. The child retains interactive secret-store and sign-in prompts, so you may need to unlock KDBX or sign in again; in-memory authentication is not transferred. Each child prioritizes the restored repository modules and imports the pinned Azure dependencies before configuration, secret-store unlock, or sign-in. A dependency-loading failure stops the script with the underlying error; it does not mean the worker VM is missing.

The PAT is validated for the configured Azure DevOps organization and stored in KDBX; Git authentication is scoped to the required clone/push operations, and credentials are not embedded in clone URLs. The build-agent password is retrieved from KDBX only when needed. Tenant IDs, subscriptions, application credentials, the PAT, and the worker password are not written to the public YAML manifests.

## Run the automated stages individually

Initialize/unlock the KDBX operator database first and follow [the KDBX instructions](SecretStorage.md#kdbx-mode). Native pipeline publishing is required after project setup. For the separate, genuinely manual Key Vault process, see the unchanged [App setup walkthrough](temp/GettingStarted%20App.md).

The following steps remain available when you prefer to run each stage yourself.

### 1. Import and clone the repository

Keep the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) separate from the workload checkout. Set `GitHubRepositoryUrl` and `LocalPath` in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)'s `ProjectSettings.yml`. In Azure DevOps, create a project, open **Repos**, select **Import**, and import [Microsoft365Dsc](Glossary.md#microsoft365dsc) into the Azure DevOps workload repository. Clone the latter to the workload checkout at `LocalPath`, but keep your PowerShell session in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) for all provisioning steps below.

```powershell
git clone "https://dev.azure.com/ORGANIZATION/PROJECT/_git/REPOSITORY" "C:\path\to\pipeline\repository"
Set-Location "C:\path\to\development\repository"
```

Preparation supports the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)'s GitHub remote. Project setup validates that the workload checkout's `origin` is the configured Azure DevOps workload repository.

### 2. Prepare the machine for the Azure path

Run the Azure-specific preparation script from an elevated PowerShell session:

```powershell
& '.\lab\Azure\00 Prep.ps1'
```

This installs the pinned `VSTeam` and `Az.Accounts` modules, sets the project name in `source/Global/ProjectSettings.yml`, and configures the Azure PowerShell defaults used by the lab scripts. It does not install AutomatedLab or enable lab-host remoting.

### 3. Restore dependencies and build

Run dependency restoration from a fresh PowerShell 7 process at the repository root, so modules loaded in the setup session do not keep package files locked:

```powershell
pwsh -NoLogo -NoProfile -File .\Resolve-Dependency.ps1 -UsePSResourceGet -WithYAML
```

The initial restore downloads the dependencies in `RequiredModules.psd1` and can take 15–20 minutes. If PSResourceGet repeatedly fails, close other PowerShell sessions that may have loaded modules from `output/RequiredModules`, then retry. ModuleFast is an alternative:

```powershell
.\build.ps1 -UseModuleFast -ResolveDependency
```

After the build succeeds, open a fresh PowerShell session at the repository root and initialize its modules:

```powershell
.\build.ps1 -Tasks azureinit
```

### 4. Configure the tenant and environment

Edit [Azure.yml](../source/Global/Azure.yml). For each environment you intend to use, set `AzTenantName` and the service flags. During setup, sign in to the tenant and select the subscription to associate with that environment. Start with one environment, such as `Dev`, and remove unused environments and their corresponding folders under `source/BuildAgents`.

The bootstrap stores tenant and subscription IDs, application IDs, secrets, and certificate material in KDBX. Do not add these values to the tracked manifest. See [the tenant configuration section](GettingStarted.md#14-set-your-azure-tenant-details) for the manifest shape and service-flag notes.

### 5. Set up application registrations and test access

Create the required applications and save their credentials in KDBX using the Azure-specific script:

```powershell
& '.\lab\Azure\10 Setup App Registrations.ps1'
```

The script does not write credentials or tenant identifiers to `source/Global/Azure.yml`. Then test the configured connections:

```powershell
& '.\lab\Azure\11 Test Connection.ps1'
```

For credential rotation, cleanup behavior, and tenant-service requirements, see [the application-registration section in the existing guide](GettingStarted.md#142-10-setup-app-registrationsps1).

### 6. Configure the Azure DevOps project

Run the project credential bootstrap first if you have not already stored the PAT and build-agent password in KDBX. It opens the configured Azure DevOps organization to create a PAT and validates it before storage:

```powershell
& '.\lab\Azure\04 Setup Project Settings KDBX.ps1'
```

Then configure the Azure DevOps project:

```powershell
& '.\lab\Azure\20 Configure AzDo Project.ps1'
```

The script creates the agent pool, environments, and workshop pipelines in Azure DevOps.

### 7. Create the worker VMs

Install the Bicep CLI if it is not already available to your PowerShell session:

```powershell
winget install --exact --id Microsoft.Bicep --source winget --accept-source-agreements --accept-package-agreements
```

Bootstrap also detects existing installs in `%LOCALAPPDATA%\Programs\Bicep CLI` and `%LOCALAPPDATA%\Microsoft\WinGet\Links`, adding the executable's directory to the current process PATH before checking it. It won't treat Winget's “no available upgrade” response as a failure if the existing CLI is available and passes `bicep --version`.

If Winget is missing, bootstrap downloads the latest official Windows x64 or
ARM64 Bicep CLI into `%LOCALAPPDATA%\Programs\Bicep CLI`. It checks the downloaded
executable before installing it and removes partial or failed downloads.
The install directory is added to the current process PATH and rediscovered on
later runs; no Winget installation or permanent PATH change is required.
This fallback requires HTTPS access to GitHub's release downloads. Download or
version-check failures stop VM creation and remain retryable through bootstrap.

Review the agent settings in [ProjectSettings.yml](../source/Global/ProjectSettings.yml), then run the Azure-specific VM creation script:

```powershell
& '.\lab\Azure\30 Create Agent VMs.ps1'
```

It creates one VM per configured environment, using the editable [Bicep template](../lab/templates/buildAgent.bicep). The script assigns a user-assigned managed identity and creates the supporting Azure resources. It adopts an existing VM with the expected name instead of creating a duplicate. The default configuration uses a NAT Gateway and public IP for outbound access; these incur recurring charges. The build-agent password is retrieved from KDBX and is not written to `ProjectSettings.yml`.

### 8. Configure and verify the agents

Use Azure VM Run Command to install and configure the Azure DevOps agent on each VM:

Agent setup validates the environment's active tenant/subscription and reads the assigned identity through `Az.Resources`, avoiding the same AutoRest cross-tenant authentication path as VM provisioning. Resource-list discovery uses the cmdlet's default listing API; after verifying the identity resource ID, a separate resource-ID read uses the managed-identity API to retrieve expanded client/principal properties. Worker `AZURE_CLIENT_ID` configuration uses those verified values; no vault roles are assigned.

Worker Run Command creation, polling, and cleanup use `Invoke-AzRestMethod` rather than the generated Run Command cmdlets. Every request checks the VM resource ID against the active subscription and uses the VM's full ARM path. Credential values remain protected parameters; asynchronous execution, bounded polling, failure reporting, and cleanup are preserved. `-Restart` only resets provisioning checkpoints; it does not fix cross-tenant token errors and unnecessarily repeats successful phases.

```powershell
& '.\lab\Azure\31 Agent Setup.ps1'
```

Confirm that the agents appear in the configured Azure DevOps agent pool and that each has a `BuildEnvironment` capability matching its environment.

### 9. Run the pipelines

Use the [pipeline and workflow guide](PipelineWorkflows.md) for detailed pipeline
components, files/configuration, input/output consumers, and dependency graphs.
It also explains why selecting environments for YAML preview does not restrict
the environments of later pipeline runs.

The project setup creates the `M365DSC build`, `M365DSC deltaReport`, `M365DSC export`, `M365DSC push`, `M365DSC reapply`, and `M365DSC test` pipelines. For pipeline permissions, first-run approvals, and pipeline behavior, follow [Running the Pipeline](GettingStarted.md#15-running-the-pipeline).

The parallel pipeline runner queues independent operations concurrently,
but waits for selected prerequisites to succeed: `export -> deltaReport` and
`push -> reapply -> test`. If only `push` and `test` are selected, test waits for
push; if only `reapply` and `test` are selected, test waits for reapply. A failed
or unconfirmed prerequisite skips its dependents instead of queueing them.
Standalone reapply/test remain available for workers with an existing
configuration; the runner does not silently queue an unselected push. These
guards apply within one invocation, not to separate management-menu sessions,
manual Azure DevOps runs, or scheduled triggers. Avoid overlapping operations
against the same tenant when verifying deployment.

To start, stop, or remove the Azure agents later, use the Azure-specific scripts under [lab/Azure](../lab/Azure/). `96 Remove Workers.ps1` also unregisters offline Azure DevOps agents whose names match the selected environment's generated VM computer name; it leaves online agents and unrelated pool members untouched. Removing agents and their resources can incur data loss; review the cleanup behavior before running a removal script.
