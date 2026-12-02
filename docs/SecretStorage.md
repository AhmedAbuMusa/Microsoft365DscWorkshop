# Side-by-side secret backends

## Choose deliberately

Run the Azure bootstrap from a fresh elevated PowerShell 7.6.10+ session:

```powershell
& '.\lab\Start Azure Lab.ps1'
```

Before dependency restoration, choose:

- **1 / KeyVault**: use existing Azure Key Vault credentials and managed-identity
  pipelines when public endpoint access is permitted in every environment.
- **2 / Kdbx**: use a portable password-encrypted operator/recovery database and
  native Azure DevOps secret variables/Secure Files, without Key Vault.

Bootstrap asks on every run, including resumes. Enter always selects KDBX,
regardless of saved configuration. The legacy `-SecretBackend` argument is
accepted for compatibility but no longer bypasses the question.
All non-secret configuration, including the selector, belongs in YAML, not KDBX.

The backend is deployment-wide, not an automatic per-environment fallback.
If policy or firewall rules block Key Vault, investigate or explicitly select
KDBX. Neither option weakens Azure Policy or public-access restrictions.
Changing backend starts independent checkpoint history; a new KDBX deployment
identity cannot inherit another database's completed work.

Use a separate Azure DevOps project when provisioning another backend. Existing
pipeline definitions with the same names but a different backend YAML path are
rejected rather than silently redirected. Existing vaults, credentials, and
applications are not migrated or removed by selecting KDBX.

## Code boundaries

- `lab/Secrets/SecretBackend.psm1`: the small shared selector/router.
- `lab/Azure/AzHelpers.psm1`: existing Key Vault implementation and common Azure
  helpers; original Key Vault APIs remain available.
- `lab/Secrets/KeyVault/PublicEndpoint.psm1`: public-only readiness guard.
- `lab/Azure/04 Setup Project Settings KDBX.ps1` and
  `lab/Azure/04 Setup Project Settings Key Vault.ps1`: parallel lab entry points for
  initializing project credential storage with the selected backend.
- `lab/Secrets/Kdbx/`: KDBX dependency restore, operator database, registration,
  protected worker certificate delivery, and native pipeline publishing.
- `pipelines/`: one set of build/export/deployment workflows for both backends.
- `pipelines/credentialInitTemplate.yml` and
  `pipelines/scripts/PipelineCredentials.psm1`: shared worker credential initialization;
  these never open the operator database.
- `pipelines/scripts/WorkloadKeyVault.psm1` and `DscRuntime.psm1`: workload-owned
  Key Vault consumption and DSC runtime behavior. Workload tasks do not import lab
  provisioning helpers. See [component contracts and legacy compatibility](Architecture.md).

Shared VM, agent installation, repository import, and lifecycle scripts call
the neutral router. They do not duplicate the storage implementations.
AutomatedLab remains on its existing path.

Bootstrap verifies imported PowerShell scripts separately from pipeline/build
YAML compatibility checks. Compatibility failures report the missing requirement
before offering a clone refresh; pipeline YAML is not parsed as PowerShell.

## Key Vault mode

Continue configuring the existing public project settings and
`CredentialVaultEnvironment` in `source/Global/ProjectSettings.yml`.
The PAT and worker password stay as placeholders and are securely collected.
`source/Global/Azure.yml` contains tenant domains and workload flags.

The bootstrap selects public-only Key Vault regardless of a legacy private
endpoint setting. `KeyVaultPublicOnly: true` also selects that behavior for
standalone scripts. A private-only vault stops before endpoint discovery.
Public network access does not remove the need for permitted firewall access,
secret-list readiness, role-assignment rights, and workload consent.

Legacy private-endpoint helpers are retained for existing explicitly administered
workflows, not invoked automatically by this selection.

## KDBX mode

KDBX is owned by the development checkout, not the GitHub pipeline source.
The imported repository supplies the normal `pipelines/build.yml`, `export.yml`,
`push.yml`, `reapply.yml`, `test.yml`, and `deltaReport.yml` entry points, their
templates, DSC content, build driver, and dependency manifest. There is no
separate `pipelines/Kdbx` workflow family.
If the imported branch lacks the normal `deltaReport.yml`, bootstrap publishes
the development-owned default during setup. An existing tracked delta workflow
is retained rather than replaced.

During project setup, `lab/Azure/PipelineCredentials.ps1` wires a small allowlist
of shared credential assets and build hooks into the selected Azure DevOps branch.
`lab/Azure/PipelineConfiguration.ps1` adapts the existing workflows without
replacing their jobs, artifact operations, or deployment environments. Environment
choices and literal pool names come from development YAML. Matrix workflows use
compile-time environment jobs so each job can reference its own authorized secret
group; older per-environment stages keep their stage names and dependencies.
Pre-existing local edits, untracked credential assets, or staged changes stop
publication rather than being overwritten. The root build driver and dependency
pins remain pipeline-owned. Pushes are never forced; GitHub is not changed.
Development edits are made only in the development checkout. The imported
checkout is not manually prepared or committed during development; bootstrap
performs the hosted-branch configuration when the operator runs it.

After tenant registration, development public YAML is synchronized and committed
to the hosted pipeline branch. Plaintext credential fields are rejected before
copying. Tenant manifests contain only `AzTenantName`, `HasSharePointOnline`,
`HasExchangeOnline`, and `Identities` entries containing only `Name`.
Discovered identifiers are delivered separately through authorized pipeline variables.

The database, encrypted backups, lock files, passphrases, store/initializer,
and provisioning scripts are not part of that allowlist. Workers still receive
only native Azure DevOps secret variables and approved Secure Files; they do not
unlock KDBX. Shared credential changes recheck pipeline configuration, secret
delivery, and Azure DevOps YAML previews while retaining completed tenant, VM,
and agent work.

```powershell
& '.\lab\Start Azure Lab.ps1'
# Press Enter at the backend prompt to select KDBX.
```

The default database path is:

```text
.local\Secrets\operator.kdbx
```

Relative paths resolve against the development checkout, not the current working
directory. The whole `.local` directory is ignored by Git, including databases,
encrypted backups, lock files, and temporary save files. Inside any Git checkout,
the store refuses directories that are not entirely ignored or contain tracked
files. Never force-add the database or its recovery files to Git.
Password encryption reduces risk but does not make publishing credentials safe:
stolen databases permit offline passphrase guessing, and deletion of the checkout
also removes its local database. Keep a separate encrypted recovery backup.
Initialization saves the selected path as non-secret `SecretStorePath` in
`ProjectSettings.yml`, using a repo-relative path for in-repo databases.
Later runs use that setting unless overridden by `-SecretStorePath` or
`M365DSC_SECRET_STORE`; absolute external paths still work.
Symbolic links/junctions and directories containing unrelated files are refused.
The directory ACL is restricted to the current Windows user and SYSTEM.

Configure all non-secret project and worker settings in `ProjectSettings.yml`.
Missing or placeholder configuration stops with the YAML field to edit; it is
never collected into KDBX. YAML always supplies the GitHub repository URL, project,
clone path, Git settings, agent pool, count, and VM settings.
Initialization prompts for a passphrase of at least 16 characters and securely
prompts for a bootstrap PAT; a PAT in YAML is never used. A missing or placeholder
VM administrator password is also securely prompted for. A configured VM password
is accepted for compatibility; prefer leaving a placeholder in YAML.
Only the PAT and VM password are saved in the project credential record.
Existing databases are unlocked without re-prompting for saved credentials,
never overwritten or populated from Key Vault.
Before every interactive existing-database passphrase attempt, choose **1 / Unlock**
(the Enter default) or **2 / New** to create a database from scratch instead.
The new-database option asks for an unused path, then a new passphrase and confirmation.
Enter accepts a unique repo-relative `.local\Secrets-<id>` directory.
Existing databases and Azure resources are never deleted or overwritten.
A fresh database receives a new deployment identity and collects fresh project
credentials during initialization; it does not reuse the old database's checkpoints.
The selected path is displayed and remembered in YAML, including when subsequent
credential collection is cancelled. Selecting **New** still starts empty; it never
copies credentials from another database. For databases created before path
remembering was added, select the previously displayed path once with
`-SecretStorePath`; initialization then remembers it.
Existing databases are not automatically moved from the old `%LOCALAPPDATA%`
default. To keep using one, select its absolute path explicitly; to relocate it,
close the store and copy the database and encrypted backup into a dedicated ignored
directory. Do not initialize a fresh database when intending to recover the old one.
Already unlocked stores and calls with an explicit `-Password` do not prompt.
An incorrect or empty passphrase at the existing-database prompt is retried in
the same phase with **Retry / Cancel** choices; press Ctrl+C to cancel.
Interactive lock, permission, and database-integrity failures explain what to
check and offer retry/cancel without replacing the database. Calls supplying
`-Password` still fail without prompting.
New passphrases require at least 16 characters; confirmation must match exactly,
including capitalization and spaces. Invalid confirmation retries confirmation,
not the already-entered passphrase.
Worker passwords require at least 12 characters and at least three of uppercase
letters, lowercase letters, digits, and symbols. Invalid worker passwords retry
only that prompt, retaining the validated PAT. The PAT must be non-empty,
unexpired, and accepted by the selected Azure DevOps organization with permission
to list projects; later workshop actions require their corresponding permissions.
PAT validation failures explain token/access or connectivity problems and offer
retry/cancel without printing the token. Each credential is saved immediately
after its validation succeeds. Cancelling or failing the worker-password prompt
keeps the saved PAT. The next initialization unlocks the same database and
requests only missing credentials; it does not treat a PAT-only record as complete.
Keep credential placeholders in YAML. `source/Global/Azure.yml` contains only
tenant domains, Boolean workload flags, and identity names. Registration stores
discovered tenant/subscription IDs and application/certificate identifiers in
encrypted `Environment/<alias>` KDBX records, not public YAML.

On the next initialization, legacy project snapshots are reduced to credentials;
their non-secret values do not override YAML, even when YAML has placeholders.
Legacy YAML identifiers are moved into encrypted KDBX records before being removed
from YAML. Existing encrypted environment records are retained and reduced to
runtime identifiers; their workload flags never override YAML. Conflicting
identifiers stop migration without discarding recovery records. Older databases
without environment records recover identifiers from the existing Azure tenant
context, saved application bindings and PFX attachments on first use; this may
require device-code sign-in, but does not recreate applications or certificates.
Recovery finishes all YAML saves before hydrating Datum's in-memory identifiers,
so file-cache reloads cannot discard recovered tenant or application IDs.
The encrypted `.bak` may still contain earlier snapshots.

Only one writer holds the database lock. KDBX uses Argon2id. Saves verify a
temporary encrypted database before atomic replacement; the previous encrypted
version is retained as `.bak`. Failed saves revert the in-memory record change.

VM provisioning in KDBX mode does not query Key Vault or configure its private
endpoints. A retry reuses any worker VM created before a later step failed.

KDBX applications use deployment-specific names and certificates for Setup,
LCM, and Export. PFX attachments and their passwords are encrypted together.
Export gets read permissions; Setup/LCM get their required update permissions.
Azure Owner is not granted merely to retrieve credentials; subscription Reader
supports connection validation. Tenant administrator consent is still needed.

Workers receive only LCM/Export PFX material through protected Run Command
parameters. Temporary PFX files and credential-bearing command resources are
cleaned up; installed worker keys remain for autonomous DSC.

For manual operations, initialize/unlock the same database first:

```powershell
$env:M365DSC_SECRET_BACKEND = 'Kdbx'
& '.\lab\Azure\04 Setup Project Settings KDBX.ps1'
& '.\lab\Azure\10 Setup App Registrations.ps1'
# Continue the documented Azure scripts in this session.
Close-M365DscSecretStore
```

Native pipeline publishing follows project/pipeline setup. Bootstrap publishes
each selected environment separately; a publication failure stops the
stage and is retried on resume.
The publisher reuses an already loaded Datum module rather than importing another
installed version. If an earlier run loaded multiple Datum versions, restart
PowerShell before resuming; the KDBX database and checkpoints are retained.
Only explicitly
trusted workshop pipeline IDs are authorized to use PFX Secure Files and password
variables. Secure Files have a 10 MB size limit.
Add production approvals/checks and restrict artifact retention/access.

```powershell
& '.\lab\Secrets\Kdbx\Publish Pipeline Secrets.ps1' -EnvironmentName Dev,Test
```

Each environment uses the variable group `M365DSC-<alias>-Secrets` and matching
Export PFX Secure Files. Runtime tasks use `M365DSC_CREDENTIAL_DELIVERY` to select
`AzureDevOps` or `KeyVault`, independently of the operator store.
The export certificate resource name `M365DSC-<alias>-Secrets.Export.pfx` is
constructed from the compile-time environment template parameter. Secure File
authorization happens before agent execution; it must not depend on a runtime
`$(...)` filename variable.
Native export receives its PFX path/password only where needed. Workload flags,
tenant domains, identity names and pool settings come from public YAML.
The publisher supplies non-secret `M365DSC_<ALIAS>_TENANT_ID`,
`M365DSC_<ALIAS>_SUBSCRIPTION_ID`, and LCM/Export `APPLICATION_ID` and
`CERTIFICATE_THUMBPRINT` variables through each authorized environment group.
Build/export hydrate these identifiers in memory only. Delta-report jobs reference
the configured environment groups to map both domains and tenant IDs.
After upgrading an existing deployment, rerun pipeline configuration/publication
to refresh the hosted groups and delta-report group references before queuing runs.

Workload flags in `source/Global/Azure.yml` must be unquoted YAML Booleans
(`true` or `false`). The publisher validates them but does not publish them or
Datum source-file annotations.
Missing or non-Boolean flags stop publication with the offending field name.

Existing KDBX pipeline definitions migrate to the corresponding normal YAML
paths using the same IDs and revision/secret-source safeguards. Legacy variable
groups are renamed in place. Tracked fork YAML and its old worker module are
retired only when clean; old Secure Files remain available for recovery/history
but are no longer referenced. Older metadata readers remain compatibility APIs,
not the configuration path of the shared workflows.

Phase 11 completes only after Azure DevOps returns compiled YAML previews for
every shared pipeline, with all configured selections and singleton selections.
Preview requests do not queue runs or deploy resources. Service compilation
failures stop the phase and retain its checkpoint for retry.
The validator uses the dedicated Azure DevOps `pipelines/{id}/preview` endpoint
with an explicit `application/json` request content type.
The API's template-parameter map contains string values, so an environment list
is encoded as a JSON-array string inside the request, including singleton lists.
It is not sent as a nested JSON array in `templateParameters`.
Its VSTeam account URL has no trailing slash: VSTeam appends the project path
without trimming it. This avoids doubled slashes and request-body loss during
URL canonicalization redirects.

No runtime KDBX bundle is needed: jobs do not need the operator password.
Azure DevOps job tokens remain preferable for supported pipeline operations;
tenant DSC/export still uses supported certificate authentication.

## Recovery and limits

Close the store before copying the encrypted database and backup. Transfer its
passphrase separately. On another supported machine, restore dependencies,
select the copied database, configure the project/environment YAML, unlock it,
and run registration/worker setup to
recover local certificates and pipeline delivery. Decryption does not depend on
the original Windows account or DPAPI key. Back up your non-secret YAML alongside
the encrypted credentials; the database is no longer a configuration snapshot.

Keep the same database to resume a deployment. Do not create another database
while intending to recover existing application bindings.
Change the database password with a compatible KDBX editor while it is closed,
then verify it opens. Automatic KDBX certificate rotation is not provided:
plan credential replacement and validation explicitly; old recovery records
are not overwritten by `-RotateCredentials`.

Encryption protects stored data, not an unlocked or compromised process.
Avoid transcripts, environment dumps and unredacted exports. MOFs, RSOP and
reports can contain private identifiers: they require restricted artifact
access and are not automatically encrypted by KDBX.

KDBX has no per-secret/subscription usage fees. The separately restored
KeePassNetStandard library is GPL-licensed; retain applicable licenses/notices
and meet redistribution/source obligations if packaging it. The hash-pinned
dependency is restored under ignored `output/Tools/Kdbx`, not installed globally.
Its .NET 10 DataProtection dependencies are isolated from pinned Az assemblies.

Local encryption/recovery and mocked cloud delivery are testable offline.
Live Azure/DevOps provisioning, actual policy behavior, and second-machine
recovery still require validation in your environment.
