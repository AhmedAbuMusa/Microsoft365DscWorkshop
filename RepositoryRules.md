# Repository Operating Rules

The [project glossary](docs/Glossary.md) defines the canonical names used in these
rules, documentation, script help, comments, and user-facing messages. Use those
names consistently; do not treat distinct repositories or checkouts as synonyms.

This document consolidates the project's ownership decisions and documented
operating conventions for contributors working with this repository. It covers
provisioning and the separately configured DSC workload.
It does not introduce a new deployment mechanism or change existing behavior.

The rules below use the same bullet-based format throughout. Detailed implementation
and recovery procedures remain in the linked documentation. If implementation and
documentation disagree, investigate and reconcile the discrepancy rather than
silently changing the intended boundary.

## 1. Two separate components

- Keep **two separate components**:
  1. **Provisioning**: prepares and manages the platform.
  2. **DSC workload**: builds and executes desired tenant configuration operations.
- Provisioning owns machine preparation, project configuration,
  secret-store initialization, repository import, tenant applications and consent,
  Azure resources, worker VMs, agent installation, and lifecycle management.
- The DSC workload owns its binaries and runtime dependencies, Azure DevOps
  pipelines, workflows, templates, workload scripts, DSC configuration, build,
  export, comparison, testing, deployment, and reapply behavior.
- [Microsoft365Dsc](docs/Glossary.md#microsoft365dsc) is configured in
  [source/Global/ProjectSettings.yml](source/Global/ProjectSettings.yml).
  `GitHubRepositoryUrl` identifies [Microsoft365Dsc](docs/Glossary.md#microsoft365dsc); do not assume
  that it is the repository behind the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper).
- `OrganizationName`, `ProjectName`, and `RepositoryName` identify the hosted Azure
  DevOps workload repository. `LocalPath` identifies the workload checkout.
  These settings have different purposes and must not be substituted for one another.
- Keep platform lifecycle state and bootstrap checkpoints in provisioning;
  keep desired Microsoft 365 tenant state in the DSC workload.
- Separate ownership does not require immediately moving existing files into new
  folders. This repository can contain both components without merging their
  execution contexts or dependency ownership.
- Do not introduce a shared-helper package or package-feed prerequisite merely
  to connect the streams. A shared executable API needs a demonstrated requirement,
  a small stable interface, and explicit versioning.

## 2. Checkout and execution ownership

- Run provisioning from the **[Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper)**, including its local script
  edits. Provisioning changes do not first need publishing to [Microsoft365Dsc](docs/Glossary.md#microsoft365dsc).
- Use the **workload checkout** for pipeline content and its
  dependencies, not as an alternative provisioning implementation.
- Never run provisioning scripts from the workload checkout as part of bootstrap.
  Workload scripts execute in the pipeline workspace, not in bootstrap.
- Resolve provisioning helpers, templates, working directories, and dependency
  search paths from the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper).
- Workload pipeline tasks execute the selected hosted workload revision and restore
  the workload's own dependencies on their agents.
- Do not copy development-restored binaries or dependency folders into the workload
  as a shortcut for dependency restoration.
- Do not require provisioning and workload dependency manifests to match.
  Each component owns the versions declared in its own
  [RequiredModules.psd1](RequiredModules.psd1).
- Make development changes in the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper). Do not manually prepare,
  edit, or commit the workload checkout as a substitute for the supported setup
  and publication flow.
- Setup-generated configuration commits and pushes use the workload checkout
  and target the Azure DevOps workload repository. They do not authorize changing
  [Microsoft365Dsc](docs/Glossary.md#microsoft365dsc).

## 3. Configuration sources of truth

- Keep non-secret operator project settings in the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper)'s
  [source/Global/ProjectSettings.yml](source/Global/ProjectSettings.yml), including
  repository selection, clone path, Git settings, pool, worker count, and VM settings.
- Read configured values rather than hardcoding the current project's URLs,
  organization, paths, environments, tenant names, or branch.
- Do not treat a KDBX operator database record as a second configuration source. YAML remains
  authoritative for non-secret configuration, even when a legacy database contains
  an older snapshot.
- Edit operator settings in the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper), not in the workload checkout.
- Omit credential fields from public YAML and collect them securely.
  Compatibility acceptance of an existing VM password is not a recommendation
  to store new passwords in YAML.
- Synchronize only the public configuration permitted by the selected workload
  contract or documented legacy adapter.
- Always populate matching public configuration values and available KDBX
  identifiers in workload YAML, preserving its schema and formatting.
- Operator and workload YAML schemas are independent despite matching filenames.
  Fill existing workload fields from operator YAML and KDBX; do not require schema
  equality or replace workload-only fields or identity lists to match operator YAML
  or a historical Git revision.
- On first bootstrap, generate application registrations and certificates against
  tenants defined in operator YAML and store credentials in KDBX. Collect missing
  operator secrets such as the Azure DevOps PAT through validated secure prompts.
- Default `CustomizeWorkload` to `false` (including when omitted). Only the two
  workload configuration files may differ from upstream; runtime assets,
  dependencies, pipelines and native credential delivery remain unchanged.
- Require explicit `CustomizeWorkload: true` in operator settings for additional
  workload adaptations, not for configuration synchronization.
  Keep KDBX operator-only in both modes; never write live secrets into Git-tracked YAML.
- For contract v1, workload
  [source/Global/ProjectSettings.yml](source/Global/ProjectSettings.yml) receives
  **`ProjectName` only**. Do not transfer the complete operator settings file.
- Do not publish PATs, worker passwords, KDBX operator database paths, local checkout
  paths, Git identity, or operator infrastructure settings through the v1 projection.
- Reject plaintext credential fields before public configuration publication.

## 4. Public tenant YAML

- In operator [source/Global/Azure.yml](source/Global/Azure.yml), each environment contains
  only `AzTenantName`, `HasSharePointOnline`, `HasExchangeOnline`, and `Identities`.
- Each identity under `Identities` contains only `Name`.
- These operator schema restrictions do not apply to workload YAML. Existing
  workload identifier fields may be populated from KDBX; secret placeholders remain
  placeholders and no plaintext credentials are published.
- Keep the workload flags as unquoted YAML Booleans: `true` or `false`, not strings.
  Missing or invalid flags must produce a field-specific validation error.
- Do not persist discovered tenant IDs, subscription IDs, application/client IDs,
  certificate thumbprints, or certificate material in public tenant YAML.
- Store discovered identifiers in the approved encrypted/operator backend and
  deliver runtime identifiers through authorized environment-scoped channels.
- Hydrate discovered identifiers in memory for runtime use; do not write the
  hydrated values back into the public YAML.
- When migrating legacy identifiers, preserve existing recovery records and stop
  on conflicting values rather than guessing which identifier is correct.

## 5. Workload contract and compatibility

- Use [M365Dsc.Workload.json](M365Dsc.Workload.json) at the workload Git root as the
  explicit opt-in to the versioned workload contract.
- Contract v1 requires integer `contractVersion: 1`, a valid `workloadRoot`, and a
  nonempty `credentialDelivery` array supporting `AzureDevOps`.
- Reject unknown versions/properties, malformed or empty manifests, absolute
  workload paths, traversal, and workload-root symlinks/junctions.
- Use `.` for a root workload or a repository-relative component path for a nested
  workload. Manifest paths use forward slashes as required by the contract.
- Prefix configured pipeline and synchronized public-data paths with `workloadRoot`.
  Nested workloads own their internal working directories and script paths;
  provisioning must not rewrite those implementations.
- Contract-aware workloads own their runtime modules, credential initialization,
  templates, and dependency fixes. Do not repair missing v1 assets by copying
  provisioning implementations into them.
- Provisioning validates interfaces, configures supported environment/pool defaults
  and delivery variables, and creates or wires the pipeline definitions.
- In configuration-only mode, wire only existing upstream YAML definitions; do not inject
  missing files or impose shared credential assets. Environment/pool default
  rewrites, compatibility fixes and delivery variables require customization.
- Configuration-only publication permits configuration commits and edits, but
  rejects staged changes or differences from upstream outside the two workload
  YAML files. Do not reset, force-push, or quietly publish other modifications.
- A missing manifest selects the existing legacy flat-layout compatibility path.
  An invalid manifest must never silently select that path.
- Preserve existing layouts and configured upstream URLs while supporting legacy
  repositories. Do not require an unrelated repository restructuring.
- Treat incompatible contract fields and credential/resource naming changes as
  interface changes requiring explicit versioned support.
- See [docs/Architecture.md](docs/Architecture.md) for the full contract and
  compatibility behavior.

## 6. Secret backends and worker delivery

- Use KDBX as the only automated operator secret store. Do not provision or access
  Key Vault in lab scripts or pipelines; the separate manual App walkthrough is
  retained for manual administration only.
- Full bootstrap initializes or unlocks KDBX without a backend-selection prompt.
- Persist `SecretStorage: Kdbx` in YAML for standalone operations; reject unsupported
  backend settings rather than silently choosing another implementation.
- Use **one normal pipeline family**, not a separate KDBX workflow
  implementation.
- The KDBX operator database is **operator/recovery-only**. Workers never open it, receive its
  passphrase, or need a runtime database bundle.
- Deliver worker credentials through native Azure DevOps secret variable groups
  and approved Secure Files.
- Automatic protected worker delivery and adapted YAML previews require
  `CustomizeWorkload: true`. In configuration-only mode, the workload's unchanged native
  credential mechanism remains workload-owned; KDBX is not a worker dependency.
- Keep operator publishing separate from workload consumption. Workload runtime
  modules must not import operator provisioning helpers.
- Use the small neutral backend router for shared platform operations rather than
  duplicating backend implementations in VM, agent, or lifecycle scripts.
- Removing automation does not migrate/delete old vaults, credentials, or applications.
- Keep certificate delivery scoped to the required LCM/Export consumers, authorize
  explicitly trusted pipelines, and clean up temporary credential-bearing files
  and command resources without removing installed keys needed for autonomous DSC.
- Avoid transcripts, credential dumps, and unredacted exports. MOFs, RSOP, reports,
  and build artifacts can also contain private information and need restricted access.
- See [docs/SecretStorage.md](docs/SecretStorage.md) for storage, publication,
  certificate delivery, and recovery procedures.

## 7. KDBX storage, validation, and recovery

- Default KDBX storage is `.local\Secrets\operator.kdbx`, resolved relative to the
  [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper), not the caller's current working directory.
- Respect an explicitly configured `SecretStorePath` and documented overrides.
  A customized path does not change the default-path rule.
- In-repository storage must use an entirely Git-ignored directory with no tracked
  files. Never force-add databases, encrypted backups, lock files, or temporary saves.
- Refuse symbolic links/junctions and directories containing unrelated files.
  Keep a separate encrypted recovery backup outside Git.
- Choosing a new database uses a fresh unused location and deployment identity;
  it must not overwrite an existing database or copy its credentials/checkpoints.
- Remember the chosen non-secret database path in project YAML, including when
  later credential collection is cancelled.
- Require a new passphrase of at least 16 characters and an exact matching
  confirmation. Retry confirmation without discarding the accepted passphrase.
- Validate the PAT against the configured Azure DevOps organization without printing
  it. Validate worker passwords with the documented length and character-class rules.
- Save each validated credential independently. A saved PAT must survive cancellation
  or failure while collecting the worker password.
- Treat a partially populated credential record as incomplete; ask only for missing
  credentials rather than redoing already successful collection.
- Preserve exclusive writer locking, verified encrypted saves, atomic replacement,
  and the previous encrypted backup. Failed saves must not leave accepted in-memory
  changes that were never persisted.
- Close the store before copying recovery files. Recovery requires both encrypted
  credentials and non-secret YAML; the database is not a complete configuration snapshot.

## 8. Authentication and permission boundaries

- Use device-code authentication for interactive Azure lab tenant sign-ins.
- Reuse the authenticated Azure token for the relevant Graph and delegated Exchange
  Online connections, verifying the expected tenant/account context.
- Keep certificate, app-secret, and managed-identity authentication noninteractive.
  Do not introduce operator prompts into autonomous worker jobs.
- Separate Setup, LCM, and Export identities and their permissions. Export uses
  read permissions; Setup/LCM receive the update permissions they require.
- Do not grant Azure Owner merely to retrieve credentials or validate a subscription.
  Tenant administrator consent remains a separate requirement.
- Do not enable restricted public access, weaken firewall rules/Azure Policy, or
  create private endpoints to get past a failure.
- Report blocked access and the needed permission or configuration explicitly.
  KDBX storage does not authorize bypassing those controls.

## 9. Pipeline ownership, branch selection, and publication

- Keep the standard entry points: `build`, `export`, `push`, `reapply`, `test`, and
  `deltaReport`.
- Preserve workload-owned jobs, stage names/dependencies, deployment environments,
  artifact operations, build driver, and dependency pins during supported setup.
- Discover bootstrap import branches from `GitHubRepositoryUrl`; discover standalone
  queue branches from the configured live Azure DevOps repository.
- Never infer a queued workload branch from the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper) or silently
  substitute `main`.
- Respect the documented bootstrap Enter behavior: reuse a still-advertised current
  workload branch, otherwise use the upstream default. Standalone run selection
  requires an explicitly chosen or supplied, verified Azure DevOps branch.
- Queue the pushed hosted revision. Queueing does not switch local checkouts,
  synchronize upstream content, publish settings, or include uncommitted edits.
- Verify every selected pipeline belongs to the configured hosted repository before
  queueing any selected runs; a mismatch stops the selection.
- Reuse matching pipeline IDs. Do not redirect unrelated definitions or silently
  change existing backend YAML paths.
- Update matching pipeline defaults for the selected branch without changing the
  repository-wide default branch or YAML CI/PR trigger filters.
- Refuse publication that would overwrite staged changes, conflicting tracked edits,
  or untracked assets. Never force-push to resolve those conflicts.
- Make repeated synchronization/adaptation idempotent: no duplicate checkout steps,
  artifact downloads, initialization hooks, or equivalent credential wiring.
- Build environment-specific Secure File names at compile time, not from runtime
  filename variables, because authorization precedes agent execution.

## 10. Azure DevOps YAML validation

- A successful pipeline-definition creation response is not proof that its YAML
  compiles or that its runtime succeeds.
- Validate pipeline YAML using the Azure DevOps preview endpoint for the selected
  branch, including all configured environments and singleton selections where
  the pipeline accepts them.
- Send preview requests with explicit `application/json` content type.
- `templateParameters` values must be strings. Encode environment lists as JSON-array
  strings, including singleton lists, not nested arrays in the parameter map.
- Require nonempty returned `finalYaml`; stop the phase on service compilation errors.
  Preview validation must not queue runs or deploy resources.
- When inspecting response properties, omit VSTeam's `-JSON` response-serialization
  switch. A JSON request body does not require that switch.
- Keep the VSTeam account URL free of a trailing slash to avoid doubled project-path
  slashes and redirect-related request-body loss.
- Preserve completed tenant/VM/agent work when retrying pipeline configuration,
  credential publication, or preview validation.
- See [lab/Azure/21 Test Pipeline YAML.ps1](lab/Azure/21%20Test%20Pipeline%20YAML.ps1)
  and [docs/SecretStorage.md](docs/SecretStorage.md) for the current preview flow.

## 11. Bootstrap checkpoints and status

- Maintain one current checkpoint per deployment, with a checkout binding to the
  active deployment. Do not choose progress by the globally newest file.
- Deployment identity distinguishes the KDBX deployment identity and hosted
  organization/project/repository.
- Keep mutable paths, Git identity, pool, sizing, and public tenant configuration
  out of deployment identity; use configuration-group invalidation for those changes.
- Invalidate affected stages and their consumers, retaining unrelated completed work.
  A branch or credential-publication change must not recreate successful tenant/VM work.
- Resume normally to retain completed work. `-Restart` deliberately archives the
  current checkpoint and starts over; it is not routine error recovery.
- Hold an exclusive deployment lease and distinguish explicit Failed, Cancelled,
  Running, and Interrupted outcomes.
- Treat status badges as **checkpoint evidence**, not live cloud health.
  Complete does not prove workers are running, agents are Online, or credentials
  and resources still exist.
- Offline status must not authenticate, unlock KDBX, restore dependencies, provision,
  retry operations, or silently substitute historical progress.
- Preserve explicit missing/corrupt/ambiguous status diagnostics. One-time documented
  legacy adoption is not permission to guess a deployment identity.
- Stable provisioning requires working tenant connections, delivered credentials,
  compiled YAML, and running workers with Online agents and correct capabilities.
  It does not require applying DSC or running every pipeline.

## 12. Interactive operations and cancellation

- Use [Start-Azure-Lab-Bootstrapper.ps1](Start-Azure-Lab-Bootstrapper.ps1) as the root
  management entry point, with underlying operations owned by the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper).
- Keep menu operations in logical dependency order and display direct prerequisites,
  conditional requirements, and remaining follow-up steps.
- Run only catalogued operations, one at a time, in isolated profile-free PowerShell
  child processes. Do not accept arbitrary command text or execute provisioning
  scripts from the workload checkout.
- Use a fresh elevated supported PowerShell session for bootstrap/preparation.
  The launcher must not elevate privileges automatically.
- Use [lab/InteractiveInput.ps1](lab/InteractiveInput.ps1) to show input rules,
  explain validation failures, and offer **Retry / Cancel**.
- Let text prompts accept the documented exit choices and secure prompts support
  cancellation without exposing the secret.
- Invalid input should retry that prompt, not restart successful provisioning or
  repeat unrelated validated credentials.
- Cancellation must retain completed checkpoints and saved credentials, release
  relevant resources/locks, and be reported as Cancelled rather than Failed.
- Require explicit confirmation for state-changing operations; Enter defaults to
  cancellation. Destructive removal uses its stronger documented confirmation.
- Errors and Ctrl+C can leave partial changes. Report the outcome and follow-up;
  do not imply automatic rollback or retry.
- Keep status labels readable without relying on colors and distinguish unknown
  evidence from successful completion.

## 13. Temporary adapters and external workload defects

- When the configured workload cannot yet be changed by its owner, implement an
  approved temporary mitigation in the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper)-owned **legacy adapter** and
  publish it through the existing configuration flow.
- Do not manually patch the workload checkout or present a legacy adapter as a permanent
  workload fix. Contract-aware workloads remain responsible for their own fixes.
- Keep adapters narrow, recognizable, and idempotent. Reject unsupported custom
  call shapes before publication rather than replacing entire owner scripts.
- Preserve explicit owner choices such as checkout settings, artifact downloads,
  retry timing, runtime imports, and unaffected reapply/validation tasks.
- Bound dependency-download retries to the documented transient restore cases.
  Do not generalize download retry behavior to tenant changes or pipeline execution.
- Preserve the documented local DSC safeguards: narrow accepted machine-name aliases,
  matching environment, required wait behavior, byte-identical staging, explicit
  local DCOM target, and cleanup with reported failures.
- A tolerated optional two-digit project suffix is not permission to accept arbitrary
  node mismatches, remote targets, or broaden TrustedHosts.
- Maintain [docs/ConfiguredWorkloadFixes.md](docs/ConfiguredWorkloadFixes.md) as the
  handoff report distinguishing owner defects, compatibility features, normal
  configuration, and external dependency bugs.
- Record evidence, owner remediation, and removal criteria so temporary mitigations
  can be retired once the workload itself is corrected.

## 14. Safety, recovery, and evidence

- Reuse matching existing resources where the supported flow allows it. A failed
  response-verification step may have already created the resource; investigate
  and resume rather than deleting the project to retry.
- Preserve existing projects/checkouts during import recovery unless the operator
  explicitly selects and confirms destructive project recreation.
- Make destructive impact clear: deleting an Azure DevOps project affects its
  repositories, pipelines, boards, and artifacts, not just the conflicting repository.
- Source rollback does not undo tenant changes, revoke credentials, remove worker
  keys, or recreate deleted infrastructure.
- Drift exercises default to preview and require explicit apply/restore selection.
  Use the exercise rollback file and verify restoration.
- Temporary DSC transport workarounds must not weaken machine authentication settings.
- Validate the changed behavior with relevant repository tests and, for workload
  interfaces, root/nested contract-aware and legacy layout cases as applicable.
- Keep offline/mock evidence separate from live Azure/DevOps evidence.
  YAML compilation does not prove runtime success; queue acceptance does not prove
  run completion; checkpoint completion does not prove live readiness.
- Follow the configuration-test workflow in [tests/README.md](tests/README.md).
  Do not report cloud operations or recovery scenarios as verified when only local
  or mocked checks were performed.
- Update directly related operating documentation when a rule, interface, or recovery
  procedure changes.

## Reference documents

- [Architecture and workload contract](docs/Architecture.md)
- [Azure bootstrap, management, checkpoints, and branch selection](docs/GettingStarted%20Azure.md)
- [Secret backends, worker delivery, and recovery](docs/SecretStorage.md)
- [Configured-workload fixes and owner handoff](docs/ConfiguredWorkloadFixes.md)
- [Project settings](source/Global/ProjectSettings.yml)
- [Public tenant settings](source/Global/Azure.yml)
- [Configuration testing guidance](tests/README.md)
