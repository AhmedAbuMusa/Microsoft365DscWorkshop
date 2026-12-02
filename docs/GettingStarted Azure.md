# Getting started with Azure-provisioned lab agents

This guide sets up the workshop using Azure PowerShell and the Bicep template to create the build-agent VMs in Azure. It does not use AutomatedLab. Use it instead of the AutomatedLab preparation and VM-creation steps in [GettingStarted.md](GettingStarted.md).

The VM agents run the workshop pipelines and apply the DSC configuration to their corresponding tenants. Azure resources such as the VMs, managed disks, NAT Gateway, and public IP incur charges while they exist.

## Prerequisites

- An Azure DevOps organization and a project where you can create pipelines, environments, and an agent pool.
- An Azure subscription and tenant for each environment you want to configure. You need sufficient permissions to create app registrations and grant tenant permissions, and to create the Azure resources and role assignments used by the agents.
- A Windows machine with PowerShell 7.6.10 or later and Git. The preparation and bootstrap scripts run from a fresh elevated PowerShell session.
- Permission to create a PAT for the Azure DevOps organization with the scopes needed to create projects and repositories, push code, and manage pipelines, environments, and agent pools. The bootstrap opens the PAT page for the configured organization and validates the token before saving it.
- The Bicep CLI when creating new VMs. The automated bootstrapper checks PATH and common per-user install locations before using `winget`. If `winget` is unavailable, it downloads the official Windows release from `Azure/bicep` on GitHub, then verifies the CLI version.

## Azure lab management menu

From the development checkout, open the management menu:

```powershell
.\Start-Azure-Lab-Bootstrapper.ps1
```

Use an elevated PowerShell 7.6.10 or later terminal for **bootstrap** or **prep**; the launcher never elevates privileges automatically. The menu itself does not require restored workshop modules or Azure sign-in. Choose the full **bootstrap** for a first deployment or to resume its saved checkpoints. For an inventory without prompts or cloud access:

```powershell
.\Start-Azure-Lab-Bootstrapper.ps1 -ListOperations |
    Format-List Id, Category, Description, DependsOn, DependsOnAny, PrerequisiteNotes, FollowUp
```

The menu includes 22 operations: the full bootstrap, a read-only **status** report, standalone KDBX initialization, and every numbered operation in `lab/Azure`: machine preparation, project Key Vault credentials, repository import, application registration, connection tests, Azure DevOps configuration, YAML previews, VM creation, agent setup, pipeline execution/cancellation/requeue, drift exercises, and worker start/stop/removal. Helper libraries are intentionally not executable menu entries. The app-registration operation is `10 Setup App Registrations.ps1`. The adjacent credential-storage options are:

- **credentials**: `04 Setup Project Settings Key Vault.ps1`, for the KeyVault backend only.
- **kdbx-credentials**: `lab/Azure/04 Setup Project Settings KDBX.ps1`, to create or unlock the operator database and initialize project credentials without Key Vault access. It reuses the configured database path (or the initializer's default), with passphrase and credential prompts inside the isolated child.

The KDBX initializer saves the database path but does not switch the selected secret backend. Use the full bootstrap to select and persist the backend used by subsequent operations. Unlocking the database in this operation does not leave it unlocked in later child processes.

- The main menu is a compact, aligned overview: number, operation ID, status badge, and short label. Blank lines and headings separate setup, workers, pipelines, optional drift exercises, and shutdown. Detailed descriptions and script paths no longer repeat on every redraw.
- Select a displayed number or operation ID to run it. Use **details &lt;number/ID&gt;** (for example `details create` or `details 11`) to inspect an operation without running it. Details pause until Enter; cancelling the pause returns to the menu. **help** (or `?`) shows commands, the color legend, and safety notes. `0`, `q`, `quit`, or `exit` leaves the menu. Invalid entries offer Retry/Cancel.
- The order follows the standalone workflow: preparation, backend credentials, repository/app setup and validation, worker creation/start/agent setup, pipeline execution and recovery, drift previews and exercises, then shutdown and removal. Full **bootstrap** remains the first shortcut for complete setup. Use operation IDs for stable selections; displayed numbers can change.
- Every operation's **details** include a **Depends on** field listing direct prerequisites by operation ID; those operations' own prerequisites also apply. `+` means all listed prerequisites; `OR` means the credential initializer for the selected backend, not both. Notes identify conditional steps such as starting stopped workers, deploying the Test baseline before applying drift, and needing a canceled run before requeue. A completed bootstrap can satisfy setup prerequisites. These are guidance, not live readiness checks: selecting an operation does not automatically run its dependencies.
- Details also show a yellow **Follow-up** field describing the remaining operations needed to finish setup, recover from changes, or return to service. For runnable scripts, details appear before input/confirmation, and the follow-up is repeated after successful execution. Long explanations wrap with aligned indentation. `->` means then; `OR` means choose an alternative, not run both. Skip unchanged completed setup stages; initial setup is most safely handled by **bootstrap**. These plans do not inspect live readiness or automatically execute additional operations.
- **Stable provisioning** here means working tenant application connections, delivered pipeline credentials, compiled pipeline YAML, and configured/running workers whose expected agents are Online with the correct environment capabilities. This does not require deploying DSC configuration or running every pipeline. Intentionally stopped/decommissioned workers are valid lifecycle end states, but are not pipeline-ready. Drift previews need no recovery; applied drift requires the same exercise's restore mode and rollback file, followed by verification.
- Colors now primarily describe **status**, matching the badges: **Green** = Complete; **Cyan** = Ready; **Yellow** = Blocked/Cancelled/Interrupted (review details); **Red** = Failed or destructive cleanup; **Magenta** = Running; **DarkGray** = Unknown/Not applicable. Removal remains explicitly labeled destructive and red regardless of its status. The full legend is available through **help**, rather than repeated above every menu. Details use yellow follow-up guidance and gray dependency/script information. Text labels remain readable without relying on color; existing change confirmations still apply.
- Operations run **one at a time**, in new profile-free PowerShell processes, with interactive secret-store and authentication prompts. The read-only **status** operation instead runs locally in the menu process and needs no restored dependencies or sign-in. No terminal restart is needed before or afterward. Child operations do not transfer in-memory credentials back to the parent.
- Execution uses only the explicit catalog of scripts in this development checkout, never arbitrary command text or scripts from the imported pipeline checkout. Child working directories and restored dependency search paths are set to this checkout.
- Environment-aware operations accept comma-separated environment names. Enter selects all configured environments except for YAML previews, which require explicit environments and a pipeline branch. Pipeline operations accept selected pipeline names. For **parallel** and **sequential**, confirm the operation, then authenticate when prompted: the isolated runner lists the available branches from the configured Azure DevOps workload repository. Choose a displayed number or an exact case-sensitive branch name; invalid input offers Retry/Cancel. They never infer a branch from the development checkout or silently use `main`. Choose the branch configured by bootstrap (for example `ahmed/deltareport-2x`). The selected branch is displayed and used for every queued run, including a deferred delta report. Cancelling branch selection queues nothing.
- Operations that change state display their impact and require `RUN`; worker removal requires `REMOVE WORKERS`. Enter defaults to cancellation. Existing script confirmations remain in place. Drift exercises default to `WhatIf` previews and also offer explicit apply/restore modes with rollback-file selection.
- Errors are reported and return you to the menu without an automatic retry or rollback. Partial changes may remain. Select an operation again only after reviewing its error; the full bootstrap retains its existing checkpoint behavior. Ctrl+C interrupts execution; it does not undo changes.
- Preparation and full bootstrap can restore/install their own prerequisites. Other operations require restored dependencies and their normal prerequisite stages. The launcher does not automatically provision missing resources. Standalone operations use the saved secret backend. Advanced script-specific options (for example credential rotation, bootstrap `-Restart`, or pipeline timeouts) remain available by invoking the underlying scripts directly.

The full bootstrap retains its existing private logs. The menu does not create transcripts or persist entered credentials.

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
| Not applicable | DarkGray | Credential initializer for the other backend. |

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

The deployment ID depends on the secret backend, the KDBX deployment identity
(when applicable), and the Azure DevOps organization/project/repository. KeyVault
deployments also distinguish the credential-vault tenant. Mutable settings such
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

`lab/Start Azure Lab.ps1` asks which secret backend to use on every run, including resumes. Press **Enter** for **Kdbx**, or select **KeyVault** when public endpoint access is permitted for every configured environment. The default is always KDBX, regardless of the previously saved choice. The legacy `-SecretBackend` argument is accepted for compatibility but does not bypass or answer the question. The non-secret selection is saved as `SecretStorage` in `source/Global/ProjectSettings.yml` for standalone scripts. One backend applies to the whole deployment; failures never silently switch backends.

Key Vault mode retains the existing application, credential, and managed-identity pipeline workflow. It signs in to `CredentialVaultEnvironment`, creates or reuses the project vault, validates the securely entered PAT, and stores the PAT and worker password there. The bootstrap now selects public-only networking: disabled or unverified public access stops with guidance to select KDBX explicitly. It does not create a private endpoint, enable public access on a restricted vault, or bypass Azure Policy. Public access still requires permitted firewall rules and RBAC.

KDBX mode keeps credentials and portable PFX certificates in a password-encrypted database, defaulting to the Git-ignored `.local\Secrets\operator.kdbx` in the development checkout. Custom external paths remain supported. It uses separate application-registration/certificate-delivery code but the same pipeline workflows as Key Vault mode. Jobs receive authorized Secure Files and secret variables, never the operator database or its passphrase. See [secret backend setup and recovery](SecretStorage.md).

Both modes import the configured GitHub repository into Azure DevOps and clone it locally for pipeline content. Provisioning always runs from the development checkout, including uncommitted script edits; provisioning changes do not need publishing to the pipeline source repository first. Start from a fresh elevated PowerShell 7 session; loaded Az.Accounts assemblies are rejected before setup.

### Repository ownership

See [provisioning/workload architecture and contract v1](Architecture.md) for the
configuration interface and legacy-repository compatibility. Existing file paths
and the configured upstream repository URL remain supported. An imported repository
without `M365Dsc.Workload.json` uses the legacy flat-layout adapter; one declaring
v1 owns its runtime assets and can place its workload at the root or in a nested
component directory.

| Content or operation | Authoritative checkout |
| --- | --- |
| Bootstrap, preparation, tenant applications, connection tests, VM creation, and agent installation | Development checkout from which `lab/Start Azure Lab.ps1` was launched. |
| Provisioning helpers, Bicep templates, secret-backend tooling, dependency versions, and local `azureinit` build | Development checkout. |
| Provisioning `ProjectSettings.yml` and `Azure.yml` | Development checkout; tenant YAML contains only names, workload flags and identity names. Discovered identifiers stay in encrypted KDBX records or Key Vault. |
| Pipeline YAML, templates, DSC configuration, and pipeline runtime dependencies | Repository at `GitHubRepositoryUrl`, imported into Azure DevOps and cloned at `LocalPath`. |
| Shared credential initialization and native build hooks | Wired into the imported pipeline repository by development-owned setup; workflow templates, stage names, deployment environments, and pipeline dependency pins remain pipeline-owned. |
| Pipeline customization and Git commits/pushes made by project setup | The Azure DevOps clone only; never the development checkout. |

The bootstrap does not execute build or provisioning scripts from the imported checkout, copy provisioning dependencies into it, or require identical dependency manifests between the repositories. Pipelines restore their own dependencies on the agents. The imported repository may contain provisioning scripts, but they are not used by the bootstrap. Its selected backend's pipeline entry points must exist.

The development checkout's non-secret project/environment configuration is synchronized into the pipeline checkout on every run and to the hosted branch after registration. Legacy repositories retain their existing YAML copy behavior. Contract v1 repositories receive only `ProjectName` in their workload `ProjectSettings.yml`, plus the name-only tenant manifest; operator paths and settings are not transferred. Edit provisioning settings in development, not in imported copies. `Azure.yml` contains only `AzTenantName`, `HasSharePointOnline`, `HasExchangeOnline`, and `Identities` entries containing only `Name`. KDBX supplies credentials and discovered identifiers in memory; identifiers are never written back into public YAML. Legacy YAML identifiers migrate into encrypted KDBX records on initialization; conflicting identifiers stop explicitly. Shared workers combine public YAML with authorized, environment-scoped identifier variables, without published metadata JSON or database access.

Existing KDBX definitions migrate to normal pipeline paths without recreating the project or pipeline IDs. Phase 11 includes Azure DevOps YAML previews after secret delivery; a successful definition-creation response alone is no longer sufficient. Previews compile the selected branch without queuing deployment runs. Resume without `-Restart` to retain completed tenant, VM, and agent work.

### Pipeline branch selection

During phase 04, every bootstrap run lists all branches advertised by the GitHub repository configured in `ProjectSettings.yml`. Enter a branch's displayed number or its exact name. Press Enter to reuse the current pipeline-checkout branch when it still exists on GitHub; for a new checkout, or a removed branch, Enter selects GitHub's default branch. Invalid input is reported and prompted again rather than silently selecting a branch.

The selected branch is synchronized into the Azure DevOps repository and checked out at `LocalPath`. If it does not exist in Azure DevOps yet, synchronization creates it from GitHub. Existing branch commits and local configuration are preserved; commits from the previously checked-out branch are not merged into a different selection. Staged changes, other tracked edits, conflicting merges, and untracked files that would be overwritten still stop the operation without a force-push.

Project setup creates YAML pipelines on the selected branch and updates existing matching pipelines' default branch to `refs/heads/<selected-branch>`. Existing YAML paths, definition settings, and secret sources are retained. The repository-wide default branch and YAML CI/PR trigger filters are not changed. A branch change repeats pipeline verification and Azure DevOps configuration/secret delivery, not completed tenant, VM, or agent provisioning.

Standalone parallel and sequential runners use the same numbered Azure DevOps branch selector. The list comes from the live configured repository, not GitHub or locally cached development branches. To skip that prompt, pass `-PipelineBranch 'feature/pipelines'` when invoking either script directly; the runner verifies that the exact branch exists in the configured repository before queueing anything. This queues the branch's pushed Azure DevOps version; it does not switch checkouts, synchronize GitHub, publish configuration, or include local edits. Changing pipeline defaults alone does not override the explicit branch sent by these runners. `-WhatIf` remains offline: it neither authenticates nor discovers or validates hosted branches.

Both runners use `OrganizationName`, `ProjectName`, and `RepositoryName` from the development `ProjectSettings.yml` to identify the hosted workload repository. Before queueing any runs, they verify that every selected pipeline is a YAML pipeline bound to that repository and display the verified repository. Missing or mismatched repositories stop the entire selection without queueing anything. `LocalPath` identifies the imported workload checkout used for provisioning and publishing; it is not the runner's working directory. `GitHubRepositoryUrl` is the import source, not a substitute for the configured Azure DevOps repository. Provisioning helpers and credentials remain development-owned; workload YAML and tasks execute from the verified hosted repository and explicitly selected branch.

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

Every recovery option asks for a fresh local checkout directory, preserving the
old checkout and its commits. The selected `ProjectName` and `LocalPath` are saved
in the development `source/Global/ProjectSettings.yml`; the repository name and
selected GitHub branch stay unchanged. Bootstrap refreshes its configuration and
starts a checkpoint for that identity, rechecking provisioning rather than
skipping work completed for the previous configuration. Existing Azure VMs and
Key Vaults are not deleted. With Key Vault storage, a renamed project needs its
own credential vault, so bootstrap runs credential setup again. A matching,
successful existing import is still reused without prompting.

The standalone import script also displays the branch menu. For explicit, noninteractive selection, it accepts `-Branch` and validates the name against the advertised GitHub branches:

```powershell
& '.\lab\Azure\05 Import GitHub Repository.ps1' -Branch 'feature/pipelines'
```

```powershell
# Prompt every time; Enter selects KDBX:
& '.\lab\Start Azure Lab.ps1'
# Optional custom KDBX location:
& '.\lab\Start Azure Lab.ps1' -SecretStorePath 'C:\PrivateWorkshop\Secrets\operator.kdbx'
```

Interactive lab prompts display their validation rules before reading a value.
If a value is invalid, the prompt explains why and offers **1 / Retry** (Enter)
or **2 / Cancel**. Text prompts also accept `q`, `quit`, or `exit`; secure prompts
can be cancelled with Ctrl+C or the retry menu. Cancelling stops bootstrap cleanly
with **Cancelled**, retains completed checkpoints, and releases the operator store.
An invalid VM password does not repeat an already validated PAT prompt. Validated
credentials are saved individually in KDBX, so cancelling the worker-password
prompt also keeps the PAT for the next run. The selected KDBX path is remembered
as `SecretStorePath` in project YAML; choosing a fresh database still collects
fresh credentials rather than copying them from another database.
Explicit noninteractive arguments, invalid YAML configuration, and unrelated
provisioning errors still stop with actionable errors rather than being hidden
in input retry loops. Authentication-provider dialogs retain their own controls.

The credential bootstrap can also be run separately with `lab/Azure/04 Setup Project Settings Key Vault.ps1`. Run it before the import-and-clone step so the PAT and build-agent password are already in Key Vault. The import-and-clone stage can then be run with `lab/Azure/05 Import GitHub Repository.ps1`; it loads the PAT from Key Vault, imports the GitHub repository into Azure DevOps, and creates the configured local checkout without continuing to tenant or VM setup. Restore the source checkout dependencies first:

If the deterministic Key Vault name is soft-deleted or identifies a vault using legacy access policies, setup does not recover, reuse, or modify that vault. It generates the next deterministic name, creates a new, empty vault, and records the selected name as a tag on the dedicated credentials resource group so later scripts continue to find it. Re-enter or recreate credentials that existed only in the old vault. The setup also grants `Reader` on that resource group to principals that need to resolve the name; this does not grant access to the vault's secrets.

```powershell
pwsh -NoLogo -NoProfile -File .\Resolve-Dependency.ps1 -UsePSResourceGet -WithYAML
& '.\lab\Azure\04 Setup Project Settings Key Vault.ps1'
& '.\lab\Azure\05 Import GitHub Repository.ps1'
```

The bootstrap restores dependencies by running `Resolve-Dependency.ps1` directly in a fresh PowerShell process. This avoids loading the YAML parser through `build.ps1` before the restore. If `PowerShell-Yaml` is already installed in `output/RequiredModules`, the bootstrap reuses it rather than replacing files that another open PowerShell session may have loaded. To refresh it manually, close all sessions using the module and rerun the dependency command with `-WithYAML`.

All 13 bootstrap phases print a numbered heading, an `Intent` describing the expected work, a start timestamp, and a finish timestamp with `Completed`, `Failed`, or `Skipped` status and elapsed seconds. Each phase closes with a `Result` describing its outcome. Durations use a monotonic stopwatch, include checkpoint/dependency work, and are reported even when a phase fails or is skipped on resume. Timestamps include the local UTC offset.

The terminal shows phase summaries, environment milestones, authentication instructions, actionable warnings, and errors. Routine script/build output, Git progress, module-import chatter, and troubleshooting details are written to a per-run UTF-8 log under `%LOCALAPPDATA%\Microsoft365DscWorkshop\AzureLabBootstrap\Logs`; its exact path is printed at startup and completion. The log file is readable only by the current Windows user and SYSTEM. Treat logs as private operational data, do not commit them, and remove old logs manually when no longer needed.

Secure input prompts remain interactive in both the bootstrap and its child PowerShell processes. Prompt responses are not captured in the detailed log; device-login codes in recognized sign-in instructions are omitted from it. Warnings about unapproved module verbs and obsolete TFS support are retained only in the detailed log. Other warnings remain visible. Failed scripts retain their terminating error and do not mark the phase complete.

Environment-specific operations print `[Environment: Dev]`-style context headers with the current operation and tenant domain. Once discovered, tenant ID, subscription ID, and Key Vault name are included. Headers identify environment switches during credential access, application registration, connection tests, VM provisioning, agent setup, and worker lifecycle operations. Initial configuration validation also lists each environment's tenant and enabled workloads. These messages never print PATs, passwords, application secrets, or certificate material.

Interactive Azure lab tenant sign-in uses device code (`Connect-AzAccount -UseDeviceAuthentication`). Open the URL displayed in the terminal, enter the displayed code, and sign in to the requested tenant; the PowerShell process does not launch an authentication browser window. Fresh sign-ins, expired-session reauthentication, Azure MFA claims challenges, and the Azure Policy audit's interactive sign-in use this flow. Device code does not bypass MFA, consent, or Conditional Access: if the tenant blocks it, authentication fails explicitly without falling back to browser/WAM login.

Sign-in is reused per tenant. Before authenticating, the helper disables WAM for the current process, so preparation does not switch authentication modes after the first sign-in. The lab saves named `M365DscWorkshop-<tenant>` user contexts through Az.Accounts' standard current-user context/token cache, so isolated PowerShell processes can reuse the same authenticated session and selected subscription. It validates the cached token and tenant domain before reuse, and does not reuse service-principal contexts for interactive administrator work. Graph and delegated Exchange Online connections use tokens from that Azure session rather than starting separate credential prompts. Certificate, application-secret, and managed-identity authentication remain noninteractive and unchanged. Lab service disconnects retain the Azure sign-in; calling `Disconnect-M365Dsc` without `-KeepAzureContext` still explicitly signs out. No administrator password or custom token file is created. An explicitly reported interactive-authentication requirement triggers a fresh device-code sign-in, while unrelated token/network failures stop the operation.

Updates to the lab's named Azure contexts do not require overwrite confirmation. The `-EnvironmentName` array filter remains separate from each scalar environment name used for app registration, logging, and Key Vault metadata loading.

After granting operator access to a credential Key Vault, both project-credential setup and tenant app registration verify secret-list access before proceeding. Azure RBAC changes are not immediately visible to the Key Vault data plane. The readiness check retries authorization failures every ten seconds for up to 61 probes (ten minutes of waits), showing the environment and vault on each retry. Other HTTP failures and explicit firewall/private-connection denials stop immediately. If access still fails, the error preserves Azure's original details and points to the role assignment, deny assignments, and network access for investigation; no additional roles or credentials are granted automatically.

If Azure reports `Public network access is disabled`, waiting or signing in again will not fix it. For this bootstrap, select KDBX explicitly and use its independent deployment workflow. Existing private-vault workflows still require approved private routing/DNS administered separately, as described below. The bootstrap does not enable public access, weaken firewall rules, or bypass policy; Azure's trusted-services option does not automatically admit a local PowerShell session.

### Legacy private endpoint workflow (not selected by the bootstrap)

The helpers below remain available for separately administered legacy setups with `KeyVaultPublicOnly: false` and no `M365DSC_KEYVAULT_PUBLIC_ONLY` process flag. The interactive bootstrap deliberately selects public-only Key Vault or KDBX instead. The following network operations are not performed when either bootstrap option is selected.

The bootstrap can discover networking during the environment's Azure sign-in; no Azure login is needed in the editor session. For a vault with public access disabled, it first reads a previously verified `M365DscPrivateEndpointSubnetId` vault tag, then queries the vault's existing private endpoints for their subnet IDs. If neither exists, it enumerates the active subscription's existing VNet subnets, excluding delegated subnets and reserved gateway/firewall/Bastion/Route Server subnets. It selects a subnet only when exactly one candidate exists. Multiple candidates are listed and require an explicit choice. If no candidate exists, it creates a dedicated `<vault-name>-vnet` in the credentials resource group, with a `private-endpoints` subnet and disabled private-endpoint network policies, then provisions the endpoint/DNS path. A unique or newly created subnet does not guarantee routing: local DNS and TCP connectivity must still pass.

After successful local connectivity validation, the subnet ID is remembered in a vault tag for future runs and credential hydration. Tenant-specific IDs are not written into Git or copied between checkouts. Existing endpoints are reused without changing their private-link connections; their DNS zone groups and links are discovered, missing VNet links are added to the existing zone, and a missing zone group is provisioned. Existing conflicting DNS zones or unapproved connections still require administrator action. Agent setup uses discovered networking too.

Automatic network creation selects the first non-overlapping `/24` starting at `10.41.0.0/24` (up to `10.255.255.0/24`) and places a `/27` endpoint subnet inside it. This avoids existing IPv4 VNet ranges in the active subscription and the worker template's `10.40.0.0/16`; it does **not** check on-premises or other subscriptions' address spaces. The chosen range and network are printed before deployment. Existing VNets are not resized or replaced. Use an explicit, administrator-approved subnet when connecting networks that might overlap; VPN, peering, DNS forwarding, and deployment/endpoint costs remain your responsibility.

An explicit setting takes precedence over discovery. For multiple candidates or a different desired network, configure the existing, reachable endpoint subnet in the development checkout's **local** `source/Global/ProjectSettings.yml` (bootstrap copies local configuration to the pipeline checkout; do not publish subscription-specific settings):

```yaml
KeyVaultNetworking:
  Stage:
    PrivateEndpointSubnetId: /subscriptions/<subscription>/resourceGroups/<network-rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<endpoint-subnet>
    # Optional connected VNets that use Azure-provided DNS:
    DnsVirtualNetworkIds:
      - /subscriptions/<subscription>/resourceGroups/<network-rg>/providers/Microsoft.Network/virtualNetworks/<provisioning-vnet>
```

Use real resource IDs, repeat the entry for each environment that needs private connectivity, and leave public-only environments absent to preserve their existing behavior. The subnet and linked VNets must already exist in that environment's subscription. Reserve enough free subnet addresses for the endpoint and ensure subnet delegations/NSGs/route policies allow private endpoints and HTTPS. The endpoint is deployed in the subnet's region, which may differ from the vault's region.

On vault creation **or reuse**, the bootstrap registers `Microsoft.Network` if needed, deploys a stable per-subnet private endpoint for the vault's `vault` service, checks connection approval, and provisions `privatelink.vaultcore.azure.net`, VNet links, and a private DNS zone group (Azure maintains the A record). The deployment is incremental and never deletes existing network resources. It also repairs configured project-credential connectivity before reading the PAT on resume. The operator needs deployment permissions in the vault resource group, subnet join permissions, VNet/DNS link permissions, and permission to approve the vault's private endpoint connection. Pending/rejected connections and policy failures stop explicitly.

Provisioning verifies that the **actual vault hostname** resolves to an allocated endpoint IP from the local machine and that TCP 443 is reachable before accessing secrets. Creating a DNS link does not create routes: an on-premises machine still needs an approved VPN/ExpressRoute connection and conditional DNS forwarding for `privatelink.vaultcore.azure.net` through an Azure DNS Private Resolver or suitable DNS forwarder. Additional DNS-linked VNets must be routed to the endpoint subnet. No VPN, peering, hosts-file overrides, firewall exceptions, or DNS forwarding servers are created automatically. Only the documented dedicated VNet/subnet address range is selected when no existing subnet is available.

Worker creation/adoption and agent setup also provision an endpoint in an otherwise isolated agent VM VNet, with a separate private DNS zone in the agent resource group. This prevents an isolated worker from resolving an unreachable provisioning-endpoint IP. Workers already in the configured or explicitly DNS-linked VNet reuse its endpoint/DNS path; those VNets must have routing in place. Workers with multiple NICs/subnets require an explicit topology and are rejected rather than guessed. DNS zones remain associated with their VNet, so do not link two zones of the same name to one VNet.

New worker subnets explicitly disable private-endpoint network policies so their deny-inbound worker NSG does not block the vault endpoint. Existing/customer subnets and their security policies are not modified automatically; ensure their policies allow the endpoint traffic before adoption.

Remembering the subnet requires permission to update the vault's tags (`Microsoft.Resources/tags/write`). Network discovery requires read access to the vault's private connections, endpoints, and subscription VNets.

The ARM template runs using the already pinned `Az.Accounts` and `Az.Resources` dependencies. No `Az.Network`, `Az.PrivateDns`, Bicep CLI, or new module versions are required during the early credential bootstrap. Existing module restore installs these prerequisites normally. Private endpoints have Azure costs; resource cleanup remains an explicit administrator action.

Preparation errors are terminating: the bootstrapper will not mark the machine-preparation phase complete or continue to dependency restoration if the preparation script detects a loaded Az.Accounts assembly or another failure.

The development Azure build initialization runs the dedicated `azureinit` workflow in a separate no-profile PowerShell process. It loads development-owned configuration and Azure build settings without reusing loaded YAML/Datum modules or running the shared `init` workflow, which also performs AutomatedLab-specific initialization. Before tenant or DevOps changes, the bootstrap imports the development checkout's pinned Az.Compute module. A failed build or module import leaves initialization incomplete and prevents later stages from running.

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
| 07 - Pipeline configuration | Always copy development-owned non-secret YAML into the pipeline checkout. |
| 08 - Development build initialization | Skip if successful; repeat after a development revision change, including tracked uncommitted provisioning/build edits. Required module imports still occur in each new session. |
| 09 - Tenant application registration | Skip if successful, including after a repository revision change. |
| 10 - Application connection tests | Skip if successful, including after a repository revision change. Later operations still establish their own connections. |
| 11 - Azure DevOps and pipeline secret delivery | Skip if successful after code changes; repeat when the selected pipeline branch changes. |
| 12 - VM provisioning | Skip if successful, including after a repository revision change. |
| 13 - Agent configuration | Skip if successful, including after a repository revision change. |

If an older checkpoint has no recorded revision, local setup (phases 06-08) is revalidated while successful cloud provisioning remains completed. Checkpoints track the development revision, not the imported pipeline revision. Checkpoints are completion records, not continuous cloud drift or credential-expiration checks. To apply changed provisioning code to already completed cloud phases, deliberately use `-Restart`; ordinary bug fixes still reach failed or pending phases without repeating successful ones.

Checkpoint data is stored under the current user's local application data with one current checkpoint per stable deployment ID and a checkout-to-deployment binding (see above). It does not contain tenant IDs, subscription IDs, or credentials. Mutable configuration changes invalidate affected stages in the same deployment instead of creating additional identity files. Selecting another project/backend/store deployment retains the previous deployment separately. Use `-Restart` to archive current progress and start over; it does not force package refresh. Use `-ForceDependencyRestore` only when installed dependency packages need to be refreshed. Restarting from scratch may repeat previously completed tenant or DevOps operations. A stage interrupted mid-operation is retried from its beginning, so its underlying operation may have partially completed before the failure. Completion markers already discarded by an earlier bootstrap version cannot be recovered automatically.

When resuming from a checkpoint created before repository separation, local preparation/build setup and Azure DevOps configuration are retried once using development-owned code. Completed tenant application, connection, VM, and agent phases are preserved.

Before running it:

- Review the non-secret settings in `ProjectSettings.yml`, including `OrganizationName`, `ProjectName`, `RepositoryName`, `GitHubRepositoryUrl`, `LocalPath`, and `CredentialVaultEnvironment`. Set `CredentialVaultEnvironment` to an environment from `Azure.yml`; that environment's Key Vault holds the project PAT and build-agent password. Keep the PAT and password placeholders as-is. Update the agent pool and VM sizing settings as needed.
- Configure the tenant domain and service flags for each environment in `Azure.yml`. Tenant/subscription IDs and application credentials are discovered during sign-in and stored in Key Vault.
- Publish pipeline changes to the GitHub branch you intend to select; provisioning changes can run directly from development. The initial GitHub-to-Azure-DevOps import is a snapshot; subsequent runs reuse the project/repository and integrate the selected branch into the pipeline checkout, then push the result to Azure DevOps without force. Updates fast-forward when possible; otherwise a merge preserves local commits on that branch, including pipeline customizations committed by project setup. GitHub itself is not modified. The import script can also be run separately to synchronize without provisioning. This is provisioning-time synchronization, not a background webhook: a GitHub push does not update Azure DevOps until the script runs. Only the selected branch is synchronized on subsequent runs; other branches and tags are not mirrored or deleted.
- Keep tenant and project-specific settings in the development checkout. Import synchronization preserves pipeline-side configuration bytes during Git updates; bootstrap then refreshes those YAML copies from development. Synchronization refuses staged changes, other tracked local edits, and non-fast-forward Azure DevOps pushes. Commit or stash conflicting pipeline-checkout edits before retrying; do not force-push over Azure DevOps changes. If GitHub updates conflict with local commits, the merge is aborted, local commits and configuration are retained, and Azure DevOps is unchanged. Resolve those conflicts manually in the configured `LocalPath` checkout before retrying. A rejected push leaves successfully integrated commits local for retry. Untracked files are retained, and Git stops if an update would overwrite them. The pipeline checkout switches to the selected GitHub branch without discarding the previous branch's commits. The project PAT needs Azure DevOps Code read/write permission and permission to contribute to the selected branch; branch policies can reject direct synchronization pushes.

The project PAT and build-agent password are stored in Azure Key Vault, not protected or written back to `ProjectSettings.yml`. Run elevated PowerShell 7 from the updated workshop checkout; repository synchronization uses the PAT from Key Vault:

```powershell
& '.\lab\Start Azure Lab.ps1'
```

Tenant administrator sign-in and consent remain interactive during app registration. The bootstrapper does not queue the DSC push pipeline; review and run tenant-changing pipelines explicitly.

To start or stop existing workers, run `lab/Azure/88 Start Workers.ps1` or `lab/Azure/89 Stop Workers.ps1` from PowerShell 7 in the development checkout (optionally with `-EnvironmentName Test`). Both scripts automatically run in a new profile-free child process and return to your existing terminal when finished; no manual terminal restart is needed before or after a run. Loaded modules and session variables in your terminal are left unchanged. The child retains interactive secret-store and sign-in prompts, so you may need to unlock KDBX or sign in again; in-memory authentication is not transferred. Each child prioritizes the restored repository modules and imports the pinned Azure dependencies before configuration, secret-store unlock, or sign-in. A dependency-loading failure stops the script with the underlying error; it does not mean the worker VM is missing.

The PAT is validated for the configured Azure DevOps organization and stored in Key Vault; Git authentication is scoped to the required clone/push operations, and credentials are not embedded in clone URLs. The build-agent password is retrieved from Key Vault only when needed. Tenant IDs, subscriptions, application credentials, the PAT, and the worker password are not written to the public YAML manifests.

## Manual Key Vault setup

The following steps describe the retained Key Vault path. For KDBX, initialize/unlock its operator database first and follow [the separate backend instructions](SecretStorage.md#kdbx-mode); common Azure scripts then route to the selected backend. Native pipeline publishing is required after project setup for KDBX.

The following steps remain available when you prefer to run each stage yourself.

### 1. Import and clone the repository

Keep your development checkout separate from the pipeline checkout. Set `GitHubRepositoryUrl` and `LocalPath` in the development checkout's `ProjectSettings.yml`. In Azure DevOps, create a project, open **Repos**, select **Import**, and import that GitHub repository. Clone it to the configured `LocalPath`, but keep your PowerShell session in the development checkout for all provisioning steps below.

```powershell
git clone "https://dev.azure.com/ORGANIZATION/PROJECT/_git/REPOSITORY" "C:\path\to\pipeline\repository"
Set-Location "C:\path\to\development\repository"
```

Preparation supports the development checkout's GitHub remote. Project setup validates that the separate pipeline checkout's `origin` is the configured Azure DevOps HTTPS repository.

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

The bootstrap stores tenant and subscription IDs, application IDs, secrets, and certificate material in Key Vault. Do not add these values to the tracked manifest. See [the tenant configuration section](GettingStarted.md#14-set-your-azure-tenant-details) for the manifest shape and service-flag notes.

### 5. Set up application registrations and test access

Create the required applications and the environment credential Key Vault using the Azure-specific script:

```powershell
& '.\lab\Azure\10 Setup App Registrations.ps1'
```

The script does not write credentials or tenant identifiers to `source/Global/Azure.yml`. Then test the configured connections:

```powershell
& '.\lab\Azure\11 Test Connection.ps1'
```

For credential rotation, cleanup behavior, and tenant-service requirements, see [the application-registration section in the existing guide](GettingStarted.md#142-10-setup-app-registrationsps1).

### 6. Configure the Azure DevOps project

Run the project credential bootstrap first if you have not already stored the PAT and build-agent password in Key Vault. It opens the configured Azure DevOps organization to create a PAT and validates it before storage:

```powershell
& '.\lab\Azure\04 Setup Project Settings Key Vault.ps1'
```

Then configure the Azure DevOps project:

```powershell
& '.\lab\Azure\20 Configure AzDo Project.ps1'
```

The script creates the agent pool, environments, and workshop pipelines in Azure DevOps.

### 7. Create the Azure build-agent VMs

Install the Bicep CLI if it is not already available to your PowerShell session:

```powershell
winget install --exact --id Microsoft.Bicep --source winget --accept-source-agreements --accept-package-agreements
```

The bootstrapper also detects existing installs in `%LOCALAPPDATA%\Programs\Bicep CLI` and `%LOCALAPPDATA%\Microsoft\WinGet\Links`, adding the executable's directory to the current process PATH before checking it. It won't treat Winget's “no available upgrade” response as a failure if the existing CLI is available and passes `bicep --version`.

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

It creates one VM per configured environment, using the editable [Bicep template](../lab/templates/buildAgent.bicep). The script assigns a user-assigned managed identity and creates the supporting Azure resources. It adopts an existing VM with the expected name instead of creating a duplicate. The default configuration uses a NAT Gateway and public IP for outbound access; these incur recurring charges. The build-agent password is retrieved from Key Vault and is not written to `ProjectSettings.yml`.

### 8. Configure and verify the agents

Use Azure VM Run Command to install and configure the Azure DevOps agent on each VM:

Agent setup validates the environment's active tenant/subscription and reads the assigned identity through `Az.Resources`, avoiding the same AutoRest cross-tenant authentication path as VM provisioning. Resource-list discovery uses the cmdlet's default listing API; after verifying the identity resource ID, a separate resource-ID read uses the managed-identity API to retrieve expanded client/principal properties. Key Vault role assignment and worker `AZURE_CLIENT_ID` configuration use those verified values.

Worker Run Command creation, polling, and cleanup use `Invoke-AzRestMethod` rather than the generated Run Command cmdlets. Every request checks the VM resource ID against the active subscription and uses the VM's full ARM path. Credential values remain protected parameters; asynchronous execution, bounded polling, failure reporting, and cleanup are preserved. `-Restart` only resets provisioning checkpoints; it does not fix cross-tenant token errors and unnecessarily repeats successful phases.

```powershell
& '.\lab\Azure\31 Agent Setup.ps1'
```

Confirm that the agents appear in the configured Azure DevOps agent pool and that each has a `BuildEnvironment` capability matching its environment.

### 9. Run the pipelines

The project setup creates the `M365DSC build`, `M365DSC deltaReport`, `M365DSC export`, `M365DSC push`, `M365DSC reapply`, and `M365DSC test` pipelines. For pipeline permissions, first-run approvals, and pipeline behavior, follow [Running the Pipeline](GettingStarted.md#15-running-the-pipeline).

The bootstrapper's parallel runner queues independent operations concurrently,
but waits for selected prerequisites to succeed: `export -> deltaReport` and
`push -> reapply -> test`. If only `push` and `test` are selected, test waits for
push; if only `reapply` and `test` are selected, test waits for reapply. A failed
or unconfirmed prerequisite skips its dependents instead of queueing them.
Standalone reapply/test remain available for workers with an existing
configuration; the runner does not silently queue an unselected push. These
guards apply within one invocation, not to separate bootstrapper sessions,
manual Azure DevOps runs, or scheduled triggers. Avoid overlapping operations
against the same tenant when verifying deployment.

To start, stop, or remove the Azure agents later, use the Azure-specific scripts under [lab/Azure](../lab/Azure/). `96 Remove Workers.ps1` also unregisters offline Azure DevOps agents whose names match the selected environment's generated VM computer name; it leaves online agents and unrelated pool members untouched. Removing agents and their resources can incur data loss; review the cleanup behavior before running a removal script.
