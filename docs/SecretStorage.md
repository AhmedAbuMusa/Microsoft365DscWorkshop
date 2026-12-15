# KDBX operator secret storage

Use the [project glossary](Glossary.md) for checkout, component, and credential
terms. The KDBX operator database belongs to provisioning, not the DSC workload.

## Automated setup

Run the Azure bootstrap from a fresh elevated PowerShell 7.6.10+ session:

```powershell
& '.\lab\Start Azure Lab.ps1'
```

KDBX is the only automated operator secret store. Bootstrap does not ask for a
backend; it initializes or unlocks the portable password-encrypted database and
persists `SecretStorage: Kdbx` for standalone operations. Unsupported backend
settings stop standalone scripts explicitly. KDBX is transparent to the selected
workload: public configuration and available KDBX identifiers always fill existing
workload YAML fields. `CustomizeWorkload: false` leaves workload code and its native
credential mechanism unchanged. With customization enabled, workers receive native Azure DevOps
secret variables and Secure Files, never the KDBX operator database or its passphrase.
All public configuration belongs in YAML, not the KDBX operator database.

For a legacy workload using native worker certificate stores with `CustomizeWorkload: false`,
bootstrap also rechecks the export certificate even when agent setup is checkpointed.
It verifies the workload identity against KDBX, tests application authentication and
checks LocalSystem private-key access on the running worker. If the certificate is
missing, the operator must approve installing the existing KDBX certificate on that
worker. The check does not repair application registrations, validate API permissions,
rotate certificates, change pipeline YAML, or start stopped workers.
Agent setup runs in a fresh PowerShell process to isolate Azure module versions.
Bootstrap reuses the passphrase entered at startup by passing a Windows DPAPI-protected
copy to that process; the protected value is cleared when the bootstrap run ends.

Automated Key Vault creation, access, role assignment, and networking have been
removed. Existing vaults and their contents are not accessed, migrated, or deleted.
The separate [manual App setup walkthrough](temp/GettingStarted%20App.md) is
retained, but its Key Vault workflow is not implemented by automated lab scripts.
A new KDBX deployment identity cannot inherit another database's completed work.

## Code boundaries

- `lab/Secrets/SecretBackend.psm1`: shared KDBX credential and metadata entry points.
- `lab/Azure/AzHelpers.psm1`: common Azure helpers, without Key Vault automation.
- `lab/Azure/04 Setup Project Settings KDBX.ps1`: initialize project credentials.
- `lab/Secrets/Kdbx/`: KDBX dependency restore, KDBX operator database, registration,
  protected worker certificate delivery, and native pipeline publishing.
- `pipelines/`: one set of build/export/deployment workflows using Azure DevOps delivery.
- `pipelines/credentialInitTemplate.yml` and
  `pipelines/scripts/PipelineCredentials.psm1`: shared worker credential initialization;
  these never open the KDBX operator database.
- `pipelines/scripts/DscRuntime.psm1`: workload-owned DSC runtime behavior.
  Workload tasks do not import lab
  provisioning helpers. See [component contracts and legacy compatibility](Architecture.md).

Shared VM, agent installation, repository import, and lifecycle scripts call
the neutral router. They do not duplicate the storage implementations.
AutomatedLab operations use the same KDBX operator storage.

Bootstrap verifies provisioning scripts in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) separately from workload
YAML compatibility checks. Compatibility failures report the missing requirement
before offering a clone refresh; pipeline YAML is not parsed as PowerShell.

## KDBX mode

The KDBX operator database belongs to provisioning in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper),
not [Microsoft365Dsc](Glossary.md#microsoft365dsc).
Public settings from operator YAML and available non-secret KDBX metadata always
populate matching workload `ProjectSettings.yml` and `Azure.yml` fields, preserving
their schemas and formatting. The default `CustomizeWorkload: false` prevents
other changes: no credential assets, runtime fixes, or workflow rewrites are introduced.
The attended native worker certificate check described above is the only exception to
automatic worker credential delivery being disabled. Live secrets never enter either checkout. Configure the native
credential mechanism already required by the unchanged workload separately.
Set `CustomizeWorkload: true` in operator settings to explicitly enable the
adaptation and protected worker-delivery behavior in the following paragraphs.
The Azure DevOps workload repository supplies the normal `pipelines/build.yml`, `export.yml`,
`push.yml`, `reapply.yml`, `test.yml`, and `deltaReport.yml` entry points, their
templates, DSC content, build driver, and dependency manifest. There is no
separate `pipelines/Kdbx` workflow family.
When customization is enabled and the workload branch lacks the normal `deltaReport.yml`, bootstrap publishes
the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned default during setup. An existing tracked delta workflow
is retained rather than replaced.

During opted-in project setup, `lab/Azure/PipelineCredentials.ps1` wires a small allowlist
of shared credential assets and build hooks into the selected Azure DevOps branch.
`lab/Azure/PipelineConfiguration.ps1` adapts the existing workflows without
replacing their jobs, artifact operations, or deployment environments. Environment
choices and literal pool names come from development YAML. Matrix workflows use
compile-time environment jobs so each job can reference its own authorized secret
group; older per-environment stages keep their stage names and dependencies.
Pre-existing local edits, untracked credential assets, or staged changes stop
publication rather than being overwritten. The root build driver and dependency
pins remain pipeline-owned. Pushes are never forced; GitHub is not changed.
Development edits are made only in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper). The workload
checkout is not manually prepared or committed during development; bootstrap
performs the hosted-branch configuration when the operator runs it.

On import and again after tenant registration, matching public values are filled into the hosted
workload branch's existing YAML templates without changing their schema or formatting.
The optional GitHub source checkout receives the same value-only updates without
automatic commits or pushes. Operator tenant manifests contain only `AzTenantName`,
`HasSharePointOnline`, `HasExchangeOnline`, and identity `Name` values. Existing
workload fields for tenant/subscription IDs, application IDs, and certificate
thumbprints may be populated from KDBX metadata. Actual secrets remain in protected
pipeline delivery when customization is enabled; otherwise the workload's native
credential mechanism remains responsible for runtime secrets. Workload PAT, password, and application-secret placeholders
are preserved, and existing plaintext credentials are rejected before writing.

The database, encrypted backups, lock files, passphrases, store/initializer,
and provisioning scripts are not part of that allowlist. Workers still receive
only native Azure DevOps secret variables and approved Secure Files; they do not
unlock KDBX. Shared credential changes recheck pipeline configuration, secret
delivery, and Azure DevOps YAML previews while retaining completed tenant, VM,
and agent work.

```powershell
& '.\lab\Start Azure Lab.ps1'
# Unlock the KDBX operator database when prompted.
```

The default database path is:

```text
.local\Secrets\operator.kdbx
```

Relative paths resolve against the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper), not the current working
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
is accepted for compatibility; prefer omitting the password field from YAML.
Only the PAT and VM password are saved in the project credential record.
Existing databases are unlocked without re-prompting for saved credentials,
never overwritten or populated from external vaults.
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
Keep credential fields out of YAML. `source/Global/Azure.yml` contains only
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
Export PFX Secure Files. Runtime tasks accept only
`M365DSC_CREDENTIAL_DELIVERY=AzureDevOps`.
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

## Local terminal disclosure

The interactive menu also offers **show-secrets / Reveal KDBX secrets locally**
under **Provisioning and validation**, immediately after **Initialize / unlock
KDBX**. It launches the viewer in an isolated terminal process, not as an
automatic bootstrap phase. Confirm **RUN** in the menu, then unlock, select
records, and confirm **REVEAL** in the viewer. Do not use this operation while
terminal recording or transcription is active.

To view existing credentials locally, run this command directly in your own
PowerShell terminal from the repository root, **not** through chat tools, CI, or
the logged [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) flow:

```powershell
& '.\lab\Secrets\Kdbx\Show Operator Secrets.ps1'
# Enter the database passphrase, select a record or all,
# then type REVEAL to display plaintext. Enter at confirmation cancels.

# To select only the stored PAT and worker-password record:
& '.\lab\Secrets\Kdbx\Show Operator Secrets.ps1' -Name ProjectSettings
```

The command uses the configured database path; `-Path` selects another database.
Invalid interactive choices and incorrect passphrases use Retry/Cancel.
The viewer only unlocks existing databases; it never offers to create a new one.
Viewing uses raw record retrieval, without
migrating legacy records or saving credentials. A session opened by the command
is closed afterwards; an already-unlocked session is preserved.
Certificate records display their passwords, not PFX attachments. Environment
records display their stored JSON unchanged. The selection list and output headings
identify each record type. `Application/<environment>/<identity>` records contain
**application IDs, not ApplicationSecret values**; selecting one explicitly warns
that no client secret is stored there. KDBX application registration uses
certificate authentication and does not create client secrets. A certificate's
PFX password is not an application client secret. Application secrets appear only if
they already exist in a selected record; missing secrets are not generated.

**Displayed values are plaintext and may remain in terminal scrollback.**
Disable transcripts/recordings and do not redirect or capture the output.
Never paste it into chat or Git. The command does not create plaintext files,
modify workload YAML, publish secrets, or copy values to the clipboard.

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
then verify it opens.

### Planned application certificate replacement

New authentication certificates have a 365-day validity period. Registration
rejects an existing certificate whose total validity exceeds 380 days and warns
when expiry is within 30 days. This checks total validity, not merely remaining
time. It does not automatically rotate credentials during bootstrap.

For an explicitly planned replacement, run from an elevated operator terminal:

```powershell
& '.\lab\Azure\10 Setup App Registrations.ps1' -EnvironmentName Dev -RotateCredentials
```

This replaces the configured environment's three application-role certificates,
not arbitrary subscription credentials. Match the S360 application and credential
IDs to the affected deployment before selecting environments. The helper adds
the new public certificate without removing existing Entra key credentials.
It preserves the old encrypted PFX/password in
`CertificateHistory/<environment>/<identity>/<thumbprint>`, stages the replacement
in `PendingCertificate/<environment>/<identity>`, and requests an application-only
Microsoft Graph token with the candidate before promoting it to the active
`Certificate/...` record. The token is not displayed or persisted.
The pending record is removed only after active-record persistence succeeds.
On validation failure the active record remains unchanged and the staged record
is retained for retry. On retry, registration resolves the target application by
its client ID and ensures the staged public certificate is registered before
requesting a token. It reuses the staged private key, does not append duplicate
public keys, and preserves existing Entra credentials. If this repair fails, the
pending record is retained and the active record remains unchanged.
If registration fails before the pending record is saved, the generated certificate
can remain in the operator's local certificate store without being promoted in KDBX.
Review its registration and usage before removing it.
Token validation allows for Entra propagation: only HTTP 401 responses containing
`AADSTS700027` with the reason `The key was not found` are retried. It makes up to
13 attempts, with a warning and a 10-second delay between attempts (up to two
minutes of retry delays), signing a fresh assertion each time. Other failures
stop immediately. If retries are exhausted, the original error is surfaced and
the pending record remains available for a later retry; active credentials are
not changed.

**Replacement is not retirement or S360 closure.** After promotion:

1. Re-run Azure DevOps configuration/public identifier synchronization and agent
   setup to deliver the new certificate and thumbprint to dependents.
2. With `CustomizeWorkload: true`, republish protected pipeline credentials and
   required Secure Files using the existing pipeline publisher; use
   `-IncludeLcmCertificate` when the workload requires it. With customization
   disabled, update the unchanged workload's native credential delivery yourself.
   Do not inject a new delivery scheme or plaintext credentials into its Git files.
3. Validate each dependent workload's authentication using the replacement,
   including setup, export and LCM operations. The Graph token test alone does
   not prove all service permissions or pipeline delivery.
4. Only then retire the exact superseded certificate/key ID in Entra through the
   approved deployment/change process. Keep encrypted history for recovery.
   No script automatically removes old Entra credentials or unrelated client secrets.

The supplied rotation control covers both certificates and client secrets with
validity greater than 380 days when their identity has Azure resource access.
This replacement flow covers this lab's certificate-backed identities only;
other flagged applications, service-principal credentials and client secrets
need separate ownership and dependent-application validation.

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
