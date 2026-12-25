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

The menu includes the full bootstrap, a read-only **status** report, standalone KDBX initialization, and numbered Azure operations: machine preparation, repository import, application registration, connection tests, Azure DevOps configuration, YAML previews, VM creation, agent setup, pipeline execution/cancellation/requeue, drift exercises, worker start/stop/removal, and app-registration cleanup. Helper libraries are intentionally not executable menu entries. The app-registration operation is `10 Setup App Registrations.ps1`.

**kdbx-credentials** runs `lab/Azure/04 Setup Project Settings KDBX.ps1` to create or unlock the KDBX operator database and initialize project credentials. It reuses the configured database path (or the initializer's default), with passphrase and credential prompts inside the isolated child. KDBX is the only supported operator secret store.

The KDBX initializer saves the database path. Unlocking the database in this operation does not leave it unlocked in later child processes.

- The main menu is a compact, aligned overview: number, operation ID, status badge, and short label. Blank lines and headings separate setup, workers, pipelines, optional drift exercises, and shutdown. Detailed descriptions and script paths no longer repeat on every redraw.
- Select a displayed number or operation ID to run it. After an operation finishes, fails, or is cancelled, press Enter to return to the menu and review its output first. Use **details &lt;number/ID&gt;** (for example `details create` or `details 11`) to inspect an operation without running it. Details pause until Enter; cancelling the pause returns to the menu. **help** (or `?`) shows commands, the color legend, and safety notes. `0`, `q`, `quit`, or `exit` leaves the menu. Invalid entries offer Retry/Cancel.
- The order follows the standalone workflow: preparation, backend credentials, repository/app setup and validation, worker creation/start/agent setup, pipeline execution and recovery, drift previews and exercises, then shutdown and removal. Full **bootstrap** remains the first shortcut for complete setup. Use operation IDs for stable selections; displayed numbers can change.
- Every operation's **details** include a **Depends on** field listing direct prerequisites by operation ID; those operations' own prerequisites also apply. `+` means all listed prerequisites. Notes identify conditional steps such as starting stopped workers, deploying the Test baseline before applying drift, and needing a canceled run before requeue. A completed bootstrap can satisfy setup prerequisites. These are guidance, not live readiness checks: selecting an operation does not automatically run its dependencies.
- Details also show a yellow **Follow-up** field describing the remaining operations needed to finish setup, recover from changes, or return to service. For runnable scripts, details appear before input/confirmation, and the follow-up is repeated after successful execution. Long explanations wrap with aligned indentation. `->` means then; `OR` means choose an alternative, not run both. Skip unchanged completed setup stages; initial setup is most safely handled by **bootstrap**. These plans do not inspect live readiness or automatically execute additional operations.
- **Stable provisioning** here means working tenant application connections, delivered pipeline credentials, compiled pipeline YAML, and configured/running workers whose expected agents are Online with the correct environment capabilities. This does not require deploying DSC configuration or running every pipeline. Intentionally stopped/decommissioned workers are valid lifecycle end states, but are not pipeline-ready. Drift previews need no recovery; applied drift requires the same exercise's restore mode and rollback file, followed by verification.
- Colors now primarily describe **status**, matching the badges: **Green** = Complete; **Cyan** = Ready; **Yellow** = Blocked/Cancelled/Interrupted (review details); **Red** = Failed or destructive cleanup; **Magenta** = Running; **DarkGray** = Unknown/Not applicable. Removal remains explicitly labeled destructive and red regardless of its status. The full legend is available through **help**, rather than repeated above every menu. Details use yellow follow-up guidance and gray dependency/script information. Text labels remain readable without relying on color; existing change confirmations still apply.
- Operations run **one at a time**, in new profile-free PowerShell processes, with interactive secret-store and authentication prompts. The read-only **status** operation instead runs locally in the menu process and needs no restored dependencies or sign-in. No terminal restart is needed before or afterward. Child operations do not transfer in-memory credentials back to the parent.
- Execution uses only the explicit catalog of provisioning scripts in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper), never arbitrary command text or provisioning scripts from the workload checkout. Child working directories and restored dependency search paths are set to the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper).
- Environment-aware operations accept comma-separated environment names. Enter selects all configured environments, including YAML previews. Pipeline operations accept selected pipeline names. For **yaml**, **parallel**, and **sequential**, authenticate when prompted (and confirm a run operation first): the isolated script lists all available branches from the configured Azure DevOps workload repository. Choose a displayed number or an exact case-sensitive branch name; invalid input offers Retry/Cancel. They never infer a branch from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) or silently use `main`. Choose the branch configured by bootstrap (for example `ahmed/deltareport-2x`). The selected branch is displayed and used for every preview or queued run, including a deferred delta report. Cancelling branch selection requests no previews and queues nothing. Direct YAML-script calls can omit `EnvironmentName` to select all configured environments and omit `PipelineBranch` to use the same numbered branch selector; explicit arguments remain supported.
- Operations that change state display their impact and require `RUN`; worker removal requires `REMOVE WORKERS`. Enter defaults to cancellation. Existing script confirmations remain in place. Drift exercises default to `WhatIf` previews and also offer explicit apply/restore modes with rollback-file selection.
- Errors are reported and remain visible until you return to the menu; there is no automatic retry or rollback. Partial changes may remain. Select an operation again only after reviewing its error; the full bootstrap retains its existing checkpoint behavior. Ctrl+C interrupts execution; it does not undo changes.
- Preparation and full bootstrap can restore/install their own prerequisites. Other operations require restored dependencies and their normal prerequisite stages. The launcher does not automatically provision missing resources. Standalone operations use the saved secret backend. Advanced script-specific options (for example credential rotation, bootstrap `-Restart`, or pipeline timeouts) remain available by invoking the underlying scripts directly.

The full bootstrap retains its existing private logs. The menu does not create transcripts or persist entered credentials.

### Dedicated private Windows development VM

Choose **development-vm** under **Private development**. This is a separate
Windows Server 2022 workstation, not a worker or an Azure DevOps agent. Its
sub-menu provides:

| Action | Result |
| --- | --- |
| Provision | Create a fresh private VM, dedicated VNet, Entra-authenticated OpenVPN point-to-site gateway, VPN/egress public IPs, NAT Gateway and restricted network rules. |
| Start | Start the existing development VM without redeploying its network. |
| Stop | Deallocate only the VM. Disks, VPN Gateway, NAT and public IPs remain billable. |
| Connection | Show the Mac VPN, VS Code Remote - SSH and private administrative RDP instructions. |
| Preserve | Deallocate, copy and verify the OS disk in a separate recovery group, then delete the active development resource group and its infrastructure. |
| Restore | Copy a selected saved specialized Windows OS disk into a new active group, then recreate the VM and VPN infrastructure. The saved source disk remains untouched. |
| Remove | Permanently delete the active development group, including its active OS disk and network resources. Previously saved recovery disks are retained. |
| DeleteSavedDisk | Require individual confirmation to delete a selected saved OS disk; remove the recovery group only if it becomes empty. |
| SSH setup | Configure a Windows or Mac client for an existing VM using a key that is **already authorized** on that VM. This does not add or verify keys on the VM. |
| Repair | With explicit approval, rerun the existing VM's private SSH/RDP extension and replace its developer authorized key with the selected client public key, without redeploying or deleting the VM or network. |

The target is the **first entry in the actual file order** of
[Azure.yml](../source/Global/Azure.yml), not an alphabetical selection or all
worker environments. Existing KDBX environment metadata supplies the tenant and
subscription. If it does not exist, device-code Azure sign-in validates the
configured tenant and offers the existing subscription selector. This operation
saves its own target binding in KDBX; it does not require tenant app registrations,
Azure DevOps, Graph access, or worker provisioning, and never writes identifiers
to the public tenant YAML.

Run **prep** and **kdbx-credentials** first if dependencies or the operator
database are missing. Provision/Restore additionally require Bicep CLI and
permission to create resource groups, Compute/Network resources and register
their providers in the target subscription. No Owner role or managed identity
is assigned to the development VM.

By default, the active group is `<ProjectName>-development-rg`, recovery disks
are in `<ProjectName>-development-disks-rg`, and resource names begin with
`<projectname>-development`. Both groups and resources are ownership-tagged
with the KDBX deployment identity. Missing/conflicting ownership or unrelated
resources cause refusal, not automatic adoption or group deletion. Worker
cleanup does not target these groups. Keep the same KDBX and original first
environment to manage them later; changing the saved target is rejected.
Azure's untagged `MDE.Windows` Defender extension is accepted only when it is
attached to the owned development VM and its publisher and type match Defender;
other unowned extensions still cause refusal.

Optional non-secret settings belong in
[ProjectSettings.yml](../source/Global/ProjectSettings.yml), not the tenant YAML:

```yaml
DevelopmentVm:
  Location: westus2
  VmSize: Standard_D4s_v5
  VnetAddressPrefix: 10.250.0.0/16
  VpnClientAddressPrefix: 172.29.240.0/24
```

Location defaults to `BuildAgents.AzureLocation`; the other defaults are shown
above. The VNet must be an aligned private `/16`, and the VPN client pool an
aligned private `/24`. The VM subnet uses the VNet's first `/24`, GatewaySubnet
uses `.255.0/27`, and the VM uses `.0.4`. The script rejects overlaps between
these networks and the worker network `10.40.0.0/16`. **You must also verify no
overlap with your Mac/home/on-premises or other connected networks** before
typing `PROVISION`; those networks cannot be discovered reliably from the
provisioning server. Keep network settings unchanged until deprovisioning.

This implementation supports **public Azure** and uses a zone-redundant
`VpnGw1AZ` gateway. Choose a region supporting that gateway, three-zone Standard
public IPs, and the requested VM size; quota, policy and regional availability
still apply. Gateway creation/removal can take 45 minutes or longer.
Provision and Restore print deployment status and Azure operation summaries
approximately every 15 seconds while the deployment runs. A status-query
warning does not mean the deployment has stopped; the script retries the query.
**Stopping the VM does not stop gateway, NAT, public IP or storage charges.**
Preserve removes the active infrastructure but the saved disk remains billable.
Use DeleteSavedDisk when that recovery copy is no longer needed.

If provisioning failed at `ConfigurePrivateSsh` but the owned VM and VPN gateway
already exist, use **Repair** instead of provisioning again. Repair checks the
VM, gateway, extension ownership and VPN client range, then reruns the extension
and applies the OS disk network restrictions. It does not repair other failed
deployment resources; inspect the original deployment and extension status.
The SSH setup payload is compressed to fit the Windows command-line limit;
repair retries the owned extension in place rather than deleting the VM or network.
If the extension fails again, the script reports its instance-view diagnostics.
From a Mac, invoke the PowerShell launcher with `-Action Repair`. Use the existing Mac key pair; the
confirmation explicitly approves replacing the VM's authorized public key.
The original deployment record remains failed even if this repair succeeds.

#### Set up SSH on the client

When choosing **Provision** or **Restore** in the **development-vm** menu,
choose the SSH client:

- **This Windows machine**: run the menu on the Windows PC you will connect
  from, and confirm `LOCAL`. The script creates or reuses
  `%USERPROFILE%\.ssh\m365dsc-development-ed25519`, prompts for a non-empty
  passphrase, verifies the key pair, and configures the `m365dsc-development`
  SSH host. After connecting to the VPN, run `ssh m365dsc-development`, or
  select that host in VS Code Remote - SSH. Do not select this option in a
  remote terminal: it would create the private key on the server instead.
- **Mac**: the menu displays the Mac-local PowerShell launcher commands and
  returns without creating Azure resources. The launcher fetches the latest
  shell script from Windows, generates or reuses the protected key on the Mac,
  configures the SSH host there, and resumes the selected operation on Windows
  using the public key only.
- **Existing public key**: paste a public key when the client cannot use either
  automated path. Its corresponding private key remains on that client.

Both automatic paths add or update a clearly marked block in the client's
`~/.ssh/config`; unrelated entries are preserved. An existing unmanaged
`m365dsc-development` host or malformed managed block is not overwritten.
The key and SSH block remain on the client if provisioning is later cancelled;
neither change creates an Azure resource. Protect the client account and keep
the key passphrase safe. SSH host key verification is still required.

For an existing VM, select **Configure SSH for an existing VM** in the same
menu. Windows setup requires the existing protected default key pair and asks
you to confirm that its public key is already installed on the VM. Mac setup
uses the launcher's `Configure` action with an existing key. This action does
not generate a new key, install a public key, or verify its authorization on
the VM; an unrecognized key will not connect. To authorize another key, use
your organization's approved VM-access procedure first.

#### Connect from the Mac

1. Install PowerShell 7 on the Mac. Choose **Mac** in the menu and run the
   displayed block in Mac Terminal. It copies the PowerShell launcher from the
   Windows [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)
   and starts it:

   ```sh
   windows_ssh_host='your-windows-ssh-host'
   windows_checkout='C:\Code\DSC\Microsoft365DscWorkshop'
   windows_scp_checkout=$(printf '%s' "$windows_checkout" | tr '\\' '/')
   case "$windows_ssh_host" in
     *@*:*) windows_scp_host="${windows_ssh_host%%@*}@[${windows_ssh_host#*@}]" ;;
     *:*) windows_scp_host="[$windows_ssh_host]" ;;
     *) windows_scp_host="$windows_ssh_host" ;;
   esac
   scp "${windows_scp_host}:${windows_scp_checkout}/lab/macos/Start-DevelopmentVm.ps1" ~/Start-DevelopmentVm.ps1 &&
   pwsh -NoProfile -File ~/Start-DevelopmentVm.ps1 \
     -WindowsSshHost "$windows_ssh_host" \
     -WindowsCheckoutPath "$windows_checkout" \
     -Action Provision
   ```

   The menu infers the Windows address from a direct SSH connection on port 22
   when possible. Otherwise replace the single `windows_ssh_host` placeholder
   with an SSH alias or `user@host`. Use an SSH alias configured on the Mac
   when connecting through a nondefault port or a tunnel. If the Windows
   username differs from the Mac username, set `windows_ssh_host` to `user@host`
   or an appropriately configured alias. Each run retrieves the
   current shell launcher over SSH and removes its temporary local copy.
   The launcher uses one temporary shared SSH connection for the Windows host
   during a run, so password-based Windows SSH normally prompts once rather
   than once per step. The connection is closed afterward; no password is
   stored. The Mac key passphrase and KDBX passphrase are separate prompts.
   The launcher creates
   `~/.ssh/m365dsc-development-ed25519` on the Mac if absent, asks for a
   **non-empty key passphrase**, validates the key pair, and runs provisioning
   over an interactive SSH connection to the Windows checkout. Only the public
   key is sent; there is no public-key paste prompt. It never overwrites existing
   key files. Use `ssh m365dsc-development` when connecting to the new VM.
   Use `-Action Restore`, `-Action Repair` or `-Action Configure` for the
   other workflows. Use `-MacPrivateKeyPath` to select a different Mac key.

   Without PowerShell on the Mac, copy `lab/macos/Start-DevelopmentVm.sh`
   from the Windows checkout and run it using `sh` with the Windows host, checkout
   path, action and optional Mac key path as positional arguments.

   The Windows menu can still be used with a manually supplied public key.
   The Windows bootstrapper cannot create files on the Mac through a
   VS Code remote terminal, so the Mac launcher must be started on the Mac.
   Never copy the Mac private key to the VM or provisioning server.
2. Install the current **Azure VPN Client** for macOS. In Azure portal, open
   the dedicated VPN gateway, select **Point-to-site configuration > Download
   VPN client**, extract the ZIP, and import `AzureVPN/azurevpnconfig.xml`.
   Connect using an account in the first configured tenant. See Microsoft's
   [Entra-authenticated point-to-site setup](https://learn.microsoft.com/en-us/azure/vpn-gateway/point-to-site-entra-gateway).
3. On the Mac, connect with `ssh m365dsc-development`, or select that host in
   **VS Code Remote - SSH**. Verify the server host-key fingerprint
   independently through Azure portal Run Command
   (`ssh-keygen -lf C:\ProgramData\ssh\ssh_host_ed25519_key.pub`) before accepting
   it. Check it again after rebuilding/restoring instead of blindly removing
   `known_hosts` entries.
4. The `developer` SSH account is a standard user, public-key-only; SSH password
   login is disabled. For elevated Windows setup/maintenance, connect using
   **Microsoft Windows App** on the Mac over VPN (RDP to the same private IP)
   as `.\devadmin`. Its generated password is stored only in KDBX under
   `DevelopmentVm/<ProjectName>/AdminPassword`. RDP requires NLA/TLS; validate
   the remote machine identity/certificate before supplying credentials.
   Provisioning from a saved disk retains that disk's administrator credentials.
5. Install Git and the repository-required PowerShell version, clone a fresh
   provisioning repository, and perform local preparation from an elevated
   Windows terminal when required. Developer tools/source, operator KDBX,
   tokens, and private keys are **not** transferred automatically. Keep daily
   VS Code work in the standard `developer` account.

The VM has **no public IP**. Only SSH/TCP 22 and administrative RDP/TCP 3389
from the VPN client pool are permitted by both the NSG and Windows Firewall.
The public IPs serve VPN termination and outbound NAT, not direct VM access.
There is no worker agent, worker managed identity, peering to worker networks,
or automatic Key Vault integration. Apply tenant VPN-user access restrictions,
MFA/Conditional Access, OS patching, monitoring and organizational policies
separately. These defaults do not prove S360 clearance.

Preserve supports the **OS disk only** and refuses attached data disks. It
requires confirmed deallocation and a successfully provisioned independent
managed-disk copy with matching source ID and size before deleting anything.
It is a recovery artifact, not an application-consistent backup or a guarantee
that applications/TPM-bound secrets will survive restoration; test recovery and
keep appropriate backups. Restore only accepts owned, unattached Gen2 Windows
recovery disks in the configured region. If provisioning fails, inspect the
Azure deployment; no automatic rollback occurs. An existing VM is not silently
overwritten: use Connection/Start, or explicitly deprovision before retrying.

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

Before project setup publishes Git changes, it displays the Azure DevOps organization, project, repository, and branch. If Git requests Microsoft authentication, use an account with access to that organization and repository; if a directory is requested, choose the directory connected to the Azure DevOps organization, which is not necessarily a workload tenant. Confirm the sign-in window's destination before authenticating.

Interactive Azure lab tenant sign-in uses device code (`Connect-AzAccount -UseDeviceAuthentication`). Open the URL displayed in the terminal, enter the displayed code, and sign in to the requested tenant; the PowerShell process does not launch an authentication browser window. Fresh sign-ins, expired-session reauthentication, Azure MFA claims challenges, and the Azure Policy audit's interactive sign-in use this flow. Device code does not bypass MFA, consent, or Conditional Access: if the tenant blocks it, authentication fails explicitly without falling back to browser/WAM login.

Sign-in is reused per tenant. Before authenticating, the helper disables WAM for the current process, so preparation does not switch authentication modes after the first sign-in. The lab saves named `M365DscWorkshop-<tenant>` user contexts through Az.Accounts' standard current-user context/token cache, so isolated PowerShell processes can reuse the same authenticated session and selected subscription. It validates the cached token and tenant domain before reuse, and does not reuse service-principal contexts for interactive administrator work. Graph and delegated Exchange Online connections use tokens from that Azure session rather than starting separate credential prompts. Certificate, application-secret, and managed-identity authentication remain noninteractive and unchanged. Lab service disconnects retain the Azure sign-in; calling `Disconnect-M365Dsc` without `-KeepAzureContext` still explicitly signs out. No administrator password or custom token file is created. An explicitly reported interactive-authentication requirement triggers a fresh device-code sign-in, while unrelated token/network failures stop the operation.

The `inventory` menu operation connects to Azure and Microsoft Graph separately with device code for each selected tenant; it can therefore display two sign-in prompts per tenant. These connections are scoped to the inventory process. Azure DevOps inventory uses the PAT stored in KDBX, not an interactive device-code sign-in. Git authentication remains controlled by the local Git credential manager.

If an inventory Azure or Graph sign-in fails, or connects to an unexpected tenant/subscription, the runner receives Retry/Cancel. Retry clears the failed service's process-scoped sign-in and starts device-code authentication again; use an account with access to the configured tenant and subscription. Completed environment checks are not repeated, and retrying Graph does not repeat a successful Azure sign-in. Cancel stops inventory and returns control to the menu. Resource-query errors are still reported rather than silently retried.

When an app's KDBX binding is missing, `inventory` searches the selected tenant for app registrations and service principals named for the role or prefixed with the role followed by `-`. It lists matching names and IDs as unverified candidates; it does not bind or modify them. A missing result applies only to these names and does not rule out differently named apps. Verify ownership and pipeline use before taking action.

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

The project setup creates definitions for the available `M365DSC build`, `deltaReport`, `export`, `push`, `reapply`, and `test` YAML pipelines. In configuration-only mode, missing upstream YAML is not added and its definition is not created. For pipeline permissions, first-run approvals, and pipeline behavior, follow [Running the Pipeline](GettingStarted.md#15-running-the-pipeline).

Before queueing, the sequential and parallel runners report missing selected definitions and ask whether to proceed with the remaining selection. They do not proceed if a missing selected definition is a prerequisite of a remaining selected pipeline. To include a missing pipeline, select a branch containing its YAML and rerun DevOps setup; configuration-only mode never adds the YAML.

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

Azure DevOps agent removal uses the PAT in KDBX, independently of Azure device-code sign-in. HTTP 401/403/404 errors identify the failing endpoint: verify the configured organization and pool, and the PAT's organization access, expiry, and **Agent Pools (Read & manage)** permission. A 404 is not treated as an absent pool or successful cleanup. Agent-record cleanup failures are nonfatal: Azure resource cleanup continues in the other selected environments, and the script returns normally with a final warning listing the incomplete agent cleanup rather than throwing an exception. Azure resource deletion and tenant/subscription validation errors still stop cleanup. Earlier deletions are not rolled back.

New Bicep worker resources, including the VM-created OS disk and snapshots, receive `Project`, `Environment`, and `ManagedBy: Bicep` ownership tags. Cleanup also checks the expected worker resource group when the VM is already gone, so rerunning **remove** can finish a previous partial cleanup. It deletes the group when its tags and **every** resource's tags match the selected project and environment. In a mixed group it retains unrelated resources, removes identified tagged worker support resources in dependency order, and deletes the group only if it becomes empty. For a known worker name and type with missing ownership tags, it asks for `DELETE <resource name>` individually; Enter skips it. Conflicting ownership tags are never overridden. Because a virtual network can be shared, cleanup also asks for confirmation before deleting one from a mixed group and retains it and its network dependencies if it contains additional or attached subnets or peerings. Review all warnings and remaining resources; Azure can reject removal while resources are in use. Existing groups and unrelated resources are not automatically claimed or retagged.

After removing workers and their Azure DevOps agents, use **remove-apps** in the menu to run `98 Cleanup App Registrations.ps1`. Select environments and type `REMOVE APPS` to confirm. The script checks for remaining worker VMs and matching agent records, then removes only the three deployment-specific setup, LCM, and export applications identified by the original KDBX bindings. Applications shared with unselected environments block cleanup. Missing bindings are reported and are not deleted by name. It removes the applications' Graph app-role grants, directory roles, and the subscription Reader assignment created during setup; Exchange role cleanup requires an Exchange connection. The operation retains encrypted certificates and environment metadata, removes completed app bindings, and invalidates affected bootstrap checkpoints. Before using the lab again, rerun app setup and update pipeline credentials and other consumers; retained certificates are reattached and verified during registration.

If none of the selected environments has an application binding, **remove-apps** reports that it removed nothing and does not contact Azure DevOps. When bindings do exist, an Azure DevOps HTTP 404 during the agent check means the organization name or PAT access needs investigation; it is not treated as proof that the agent pool is absent.

For registrations without a binding, **remove-unbound-apps** searches selected tenants for the exact Setup, LCM, and Export application names or names starting with those names followed by `-`. It connects to Microsoft Graph using device code, displays each matching registration's tenant, name, app ID, and object ID, and requires `DELETE <app ID>` for each deletion; Enter skips, and `q` stops further review. Matching names do not prove ownership or inactivity: check owners, workers, pipelines, and other consumers first. The operation skips any app ID bound anywhere in the current KDBX; use **remove-apps** for those. It does not check other databases, explicitly clean up service principals or role grants, or update bootstrap checkpoints. Check those separately. A direct invocation with `-WhatIf` lists candidates without deleting them.
