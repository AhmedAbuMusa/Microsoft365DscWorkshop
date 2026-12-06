# Provisioning and workload boundaries

Use the canonical names in the [project glossary](Glossary.md). In particular,
the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper), workload checkout, and pipeline workspace are distinct.

The repository has two logical components, connected by a versioned configuration
contract rather than a shared implementation folder:

| Component | Owned content | Responsibility |
| --- | --- | --- |
| Provisioning | `lab/`, the management launcher, operator project/environment settings | Prepare machines, credentials, tenant applications, Azure DevOps resources, and worker VMs; manage their lifecycle. |
| DSC workloads | `pipelines/`, `.build/`, `source/` DSC configuration, `export/`, workload build and dependency manifests | Build, export, compare, test, and apply desired tenant configuration. |

Existing file locations and entry points are retained. The architecture boundary
does not depend on first moving files into new folders. In particular, operator
settings remain at `source/Global/ProjectSettings.yml`; the workload receives a
separate, restricted projection, not ownership of the operator settings.

Workload tasks consume workload-owned runtime modules under `pipelines/scripts/`.
`PipelineCredentials.psm1` consumes native Azure DevOps credentials and legacy
metadata; `DscRuntime.psm1` owns DSC status and LCM runtime operations.
They do not load operator provisioning helpers. Provisioning does not execute
provisioning scripts from the workload checkout. Each DSC workload restores the versions
in its own `RequiredModules.psd1`; dependency versions are not compared to those
used by the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper).

The operator-side `lab/Secrets/Kdbx/PipelinePublisher.psm1` publishes authorized
credentials without importing a workload module or consuming worker credential
environment overrides. The old `PipelineSecrets.psm1` import remains as a legacy
compatibility facade for callers that previously used publishing and worker APIs
together; current provisioning and workload entry points use their own APIs directly.

## Contract v1

A workload repository opts in by committing `M365Dsc.Workload.json` at its Git root:

```json
{
  "contractVersion": 1,
  "workloadRoot": ".",
  "credentialDelivery": ["AzureDevOps"]
}
```

- `contractVersion` is the integer `1`. Unknown versions, unknown properties,
  malformed JSON, and empty manifests fail explicitly; they do not enable legacy mode.
- `workloadRoot` is `.` for a workload-only repository or the repository-relative
  component directory, for example `workloads`. Nested paths use forward slashes.
  Absolute paths, traversal, and workload-root symlinks/junctions are rejected.
- `credentialDelivery` contains only `AzureDevOps`. KDBX is the operator's
  encrypted recovery store; workers receive environment-scoped secret variable
  groups and approved Secure Files, never the database or its passphrase.
  Legacy vault delivery declarations are rejected, not silently migrated.

Paths inside the component retain their normal shape: `pipelines/build.yml`,
`build.ps1`, `build.yaml`, `RequiredModules.psd1`, and `source/Datum.yml`.
Provisioning prefixes Azure DevOps YAML definition paths and synchronized public
configuration paths with `workloadRoot`. For a nested component, its own YAML must
set task working directories and script paths appropriately for that component;
provisioning does not rewrite workload task implementations or their internal paths.

The six standard entry points are `build`, `export`, `push`, `reapply`, `test`,
and `deltaReport`. The optional `pipelines/Troubleshooting/winrmDiagnostics.yml`
is a diagnostic workflow, not a credential-delivery prerequisite.
Workloads own their templates, credential initialization, and runtime modules.
Provisioning validates required inputs, configures entry-point environment/pool
defaults and credential-delivery variables, and creates/wires Azure DevOps pipeline
definitions. It does not replace runtime assets or inject steps into templates
when the workload declares a contract.

Public configuration transferred into the workload is:

| File relative to the workload root | Contract v1 contents |
| --- | --- |
| `source/Global/ProjectSettings.yml` | `ProjectName` only. |
| `source/Global/Azure.yml` | Environment aliases with `AzTenantName`, Boolean workload flags, and identity names only. |

The contract does not transfer PATs, worker passwords, KDBX operator database paths,
local checkout paths, Git identity, or infrastructure settings. Pipeline credentials
and discovered identifiers use authorized Secure Files/variable-group channels.
The KDBX operator database is never published, and no automated runtime accesses a vault.
Missing worker credentials fail closed. Local template-only builds can use
synthetic identifiers before tenant applications exist.

Configured entry points receive `M365DSC_WORKLOAD_CONTRACT_VERSION: '1'`.
An absent version remains compatible with existing pipelines; an unsupported
version is rejected by the workload runtime checks.
Full bootstrap retains the historical stage/checkpoint names, but contract-aware
workloads perform their build initialization in their pipeline workspace, not
during bootstrap in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper).

## Legacy repositories remain supported

When `M365Dsc.Workload.json` is absent, provisioning uses the existing flat layout
and compatibility adapter. No manifest or folder restructuring is required in
repositories such as
[AhmedMahmoudMS/Microsoft365DscWorkshop](https://github.com/AhmedMahmoudMS/Microsoft365DscWorkshop).
[Microsoft365Dsc](Glossary.md#microsoft365dsc) URL is not changed.

The legacy adapter preserves the existing public settings copy, pipeline YAML
adaptation, credential-runtime asset publication, and normal pipeline paths.
For legacy deployment jobs that invoke a local `build.ps1` through `PowerShell@2`,
the adapter inserts `checkout: self` before the steps when no explicit checkout
exists. Repeated configuration does not duplicate it. Explicit checkout choices
(including `none` or another repository) and their settings are preserved.
Ordinary jobs and contract-aware workload templates are not changed by this repair.
Legacy deployment jobs invoking `startConfiguration` or `StartDscConfiguration`
through that local build script also receive an explicit current-run MOF artifact
download immediately before deployment when none is already declared. It downloads
`MOF_$(BuildEnvironment)` into `$(System.DefaultWorkingDirectory)\output\MOF`;
the artifact already contains the environment subdirectory. Existing MOF,
all-artifact or dynamically named downloads are preserved, as are unrelated
downloads. Reapply and state-validation jobs do not receive this handoff.
Legacy push and reapply deployment jobs also initialize modules on the deployment
worker through `InitializeModuleFolder` in PowerShell 7 before running DSC in
Windows PowerShell. An existing explicit initializer is retained. The legacy
runtime publisher supplies the guarded AADGroupsSettings patch and a small
InvokeBuild hook file, without replacing the owner's DSC task script. The hooks
patch the restored, workload-pinned module before copying, then compare the
installed pinned class file with that patched source. A mismatch fails
initialization rather than accepting a failed copy. Contract-aware workloads
own their dependency fixes and do not receive these legacy assets or hooks.
For legacy workloads with `Resolve-Dependency.ps1`, the runtime publisher also
supplies `.build\PSResourceRetry.ps1` and narrowly adapts the two recognized
PSResourceGet restore calls. Each call retries transient failures up to five
attempts with fixed 30-second intervals, preserving its package parameters.
Unsupported owner restore options or customized warning handlers stop
adaptation before files are changed. Reconfiguration is idempotent; the complete
resolver is not replaced with the development version. Contract-aware workloads
remain responsible for their own restore resilience. No pipeline or tenant
operation is retried by this download-level mitigation.
The legacy runtime publisher removes tracked `WorkloadKeyVault.psm1` consumers
when publishing the shared Azure DevOps runtime; local edits are rejected before
retirement. Template delivery defaults and allowed values are AzureDevOps-only.
For recognized legacy `StartDscConfiguration` tasks, the publisher narrowly
adapts the initial and retry push calls to a [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned
`pipelines\scripts\Start-LocalDscConfiguration.ps1` helper. It requires exactly
one configuration MOF whose filename matches the current machine or `localhost`.
It also accepts a narrow legacy alias: the same `Lcm` project stem (letters and
hyphens) and Dev/Test/Prod suffix, differing only by an optional exactly two-digit
project suffix, such as `LcmDSCProd` and `LcmDSC79Prod`. Alias deployment additionally
requires `BUILDENVIRONMENT` to match that suffix and logs a warning.
For every accepted machine-named MOF, deployment requires `-Wait` and stages a
byte-identical temporary `localhost.mof`. An existing `localhost.mof` needs no
staging. DSC receives a hostname-free local CIM session (`New-CimSession` without
`-ComputerName` or explicit transport options), never an addressed DCOM session,
even to `localhost`. The addressed DCOM route fails to marshal DSC configuration
bytes; the hostname-free route accepts the same MOF without encoding conversion.
The original artifact is unchanged. The temporary file/directory and session are
cleaned up after success or failure; cleanup failures are reported.
This avoids implicit WinRM workgroup authentication without changing TrustedHosts.
Other mismatches stop with an actionable diagnostic; intentional remote deployment
requires owner-managed authentication.
Custom deployment call shapes are rejected before publication. Owner imports,
retry timing, reapply and validation tasks remain unchanged. Contract-aware
workloads own their transport and do not receive this adaptation.
It does not copy the KDBX operator database, provision from the workload checkout,
or require matching provisioning/workload dependency manifests.
This compatibility path is intentionally distinct from the contract-aware path:
the latter never repairs a missing runtime asset by copying provisioning-owned code.

The [configured workload handoff report](ConfiguredWorkloadFixes.md) separates
confirmed workload defects, compatibility features, normal deployment
configuration, and external dependency bugs, with validation and removal criteria.

To opt a legacy workload into v1, first supply its workload-owned runtime files,
templates, and supported parameter interfaces, then add the manifest. A missing
or incompatible input stops setup with an actionable error. Existing pipeline
IDs are reused when repository and expected YAML paths still match; a manifest
does not authorize redirecting unrelated pipelines.

## Operating and evolving the boundary

- Keep desired tenant state in the workload component and platform lifecycle
  state/checkpoints in provisioning.
- Review changes to contract fields and credential/resource naming as interface
  changes. Incompatible changes require a new contract version and explicit support.
- Test workload-only checkouts without `lab/`, as well as legacy flat and nested
  layouts. Service YAML previews remain the authoritative compilation check.
- Upgrade runtime dependencies in the workload, not by automatically taking helper
  changes from the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper).
- Introduce a version-pinned package only if both components demonstrably need a
  small stable executable API. There is no shared-helper package or package feed
  prerequisite today.
- Rolling back source code does not undo tenant changes, revoke credentials, or
  restore deleted infrastructure. Retain the existing explicit confirmations,
  bootstrap checkpoints, and exercise-specific recovery procedures.
