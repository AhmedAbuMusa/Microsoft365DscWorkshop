# Pipeline and workflow guide

This guide describes the six Azure DevOps pipelines, their constituent files,
configuration, inputs, outputs, and dependencies. Use the [glossary](Glossary.md)
for repository, machine, and credential terminology.

## 1. Scope and source of truth

Azure DevOps executes the selected **hosted workload revision**, not uncommitted
files in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper).
The Azure DevOps workload repository is imported from
[Microsoft365Dsc](Glossary.md#microsoft365dsc) and synchronized through the
**Workload checkout** configured by `LocalPath`.

The configured workload baseline reviewed for this guide is branch
`ahmed/deltareport-2x`, revision
`8a7dbb449c9f77ee9f529bb22f41e7cd17a77fff`, reviewed on 2026-12-06.
Descriptions marked **configured workload** refer to that baseline. Recheck
the selected branch when its definitions change.

Source links below open the corresponding files in the
[Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper). The same
workload-relative paths identify their counterparts in the workload checkout;
the linked files are not evidence that the two copies are identical.
Provisioning preserves workload-owned workflows rather than replacing them
wholesale. See [component ownership](Architecture.md).

### Important differences between the two copies

| Area | Configured workload baseline | Local template |
| --- | --- | --- |
| `test` pipeline | Initialize modules, then check the existing LCM configuration; no tenant configuration application. | [test.yml](../pipelines/test.yml) builds, applies, and validates fresh configuration, like push. It changes tenant configuration. |
| Stage layout | Environment-specific stages, such as `BuildTest`, `StartConfigDev`, and `TestConfigProd`. | A shared environment-matrix stage and stages containing per-environment jobs. |
| Push promotion | Test -> Dev -> Prod deployment gates when the preceding environment is also selected. | The matrix templates do not encode that cross-environment promotion chain. |
| Default environments | The five environment-selecting entry points default to Dev, Test, and Prod. | Their checked-in defaults select Dev and Test; provisioning can adapt defaults. |
| Delta-report parameters | `sourceTenant`. | Also supports synthetic-destination and identifier-anonymization options. |

Do not infer whether a run writes tenant configuration from its display name
alone. Inspect its selected YAML and templates, particularly for `test`.

## 2. Pipeline, template, workflow, and task

| Component | Meaning | Defined in |
| --- | --- | --- |
| Pipeline definition | Azure DevOps entry point: stages, jobs, agents, parameters, resources, and artifact transfers. | The six entry-point YAML files under [pipelines](../pipelines/). |
| Pipeline template | A reusable stage/job/step definition; not another runnable pipeline. | Files such as [buildTemplate.yml](../pipelines/buildTemplate.yml) and [testDscTemplate.yml](../pipelines/testDscTemplate.yml). |
| Build workflow | A named sequence of Invoke-Build tasks, selectable through `build.ps1 -Tasks`. | `BuildWorkflow` in [build.yaml](../build.yaml). |
| Build task | One named unit of PowerShell work. Pipelines may invoke tasks directly without a workflow alias. | [.build](../.build/) and task libraries imported from pinned modules. |
| Pipeline run | One execution at a selected revision, with its own artifacts and result. | Azure DevOps runtime. |
| Bootstrap | The resumable provisioning workflow; it prepares prerequisites and previews pipeline YAML, not the DSC tenant baseline. | [Start Azure Lab.ps1](../lab/Start%20Azure%20Lab.ps1). |

For example, push wraps three reusable workflows:

```text
push pipeline
  build workflow              -> compile desired configuration
  startConfiguration workflow -> apply the compiled MOF
  testConfiguration workflow  -> verify the applied configuration
```

Workflows do not themselves define Azure DevOps agents, cross-run artifact
selection, deployment approvals, or cross-pipeline scheduling.

### Build workflows used by the pipelines

| Workflow or direct task | Main work | Used by |
| --- | --- | --- |
| `build` | Validate configuration, resolve Datum inheritance, validate resources, prepare compilation, compile node MOFs and LCM metadata. | build and push; also the local deploying test template. |
| `export` | Clean export output, initialize modules/configuration, export configured resources, compile the exported configuration scripts. | export. |
| `exportConvert` | Convert exported MOFs to YAML in the export output directory. | export, with `continueOnError: true`. |
| `deltaReport` | Merge tenant exports and generate HTML comparisons. | deltaReport. |
| `startConfiguration` | Require Windows PowerShell 5.1 and apply the newly compiled configuration. | push; also the local deploying test template. |
| `testConfiguration` | Require Windows PowerShell 5.1 and check existing LCM desired state. | Configured workload push, reapply, and test. |
| `StartExistingDscConfiguration` | Direct task: call `Start-DscConfiguration -UseExisting`. | reapply. |
| `InitializeModuleFolder` | Direct task: restore/prepare pinned worker modules. | build, export, push, reapply, and test. |
| `InitializeModuleFolderForDeltaReport` | Direct task: prepare modules for offline comparison. | deltaReport. |
| `testDeploymentDscConfiguration` | Direct task: validate deployment on nodes identified by the current run's downloaded MOFs. | Local push and deploying test templates. |

Other workflow aliases include `rsop` (resolve configuration without compilation),
`pack` (checksums, module archives, artifact packaging, acceptance checks), and
initialization helpers. The default `.` workflow runs `build` then `pack`.
However, the explicit pack step in the build pipeline is **disabled**, so a
normal build pipeline run does not execute the default workflow's full packaging.

Build/export/report pipeline steps use PowerShell 7. Deployment and DSC state
testing use Windows PowerShell 5.1. The Azure bootstrap's local `azureinit`
workflow is provisioning-specific, not an additional Azure DevOps pipeline.

## 3. Shared files and configuration

| File or configuration | Responsibility |
| --- | --- |
| [build.ps1](../build.ps1) | Build driver: dependency resolution, Invoke-Build task/workflow execution, and configuration filtering. |
| [build.yaml](../build.yaml) | Workflow aliases, module task imports, build settings, and Pester settings. |
| [RequiredModules.psd1](../RequiredModules.psd1) | Pinned runtime/build dependencies, including Microsoft365DSC and DSC tooling. |
| [source/Datum.yml](../source/Datum.yml) | Configuration stores, inheritance precedence, and merge rules. |
| [source/BuildAgents](../source/BuildAgents/) | Node names, environment assignments, and node-specific desired configuration. |
| [source/2-EnvironmentConfig](../source/2-EnvironmentConfig/), [source/1-AllTenantsConfig](../source/1-AllTenantsConfig/), [source/0-DscConfiguration](../source/0-DscConfiguration/) | Environment overrides, shared tenant baselines, and base DSC/LCM configuration. |
| [source/Global/Azure.yml](../source/Global/Azure.yml) | Public environment-to-tenant mapping, workload licensing flags, and application identity names. Runtime identifiers/credentials are hydrated, not persisted here. |
| [source/Global/ProjectSettings.yml](../source/Global/ProjectSettings.yml) | Operator settings select the organization, project, repository, agent pool, GitHub source, and workload checkout. Only the supported public projection is synchronized to the workload. |
| [source/RootConfiguration.ps1](../source/RootConfiguration.ps1), [source/CompileRootConfiguration.ps1](../source/CompileRootConfiguration.ps1) | Compile resolved configuration into node-specific MOFs. |
| [.build/ConfigDataPreparation.ps1](../.build/ConfigDataPreparation.ps1), [.build/DscCompileTasks.ps1](../.build/DscCompileTasks.ps1), [.build/DscCompileHelpers.ps1](../.build/DscCompileHelpers.ps1) | Prepare configuration and resource metadata and coordinate compilation. |
| [export/ExportConfiguration.yml](../export/ExportConfiguration.yml) | List of resource types to export; an export is not necessarily a complete inventory of every tenant service. |
| [credentialInitTemplate.yml](../pipelines/credentialInitTemplate.yml), [PipelineCredentials.psm1](../pipelines/scripts/PipelineCredentials.psm1) | Deliver and hydrate runtime credentials; download the selected export certificate when needed. |
| [environmentMatrixTemplate.yml](../pipelines/environmentMatrixTemplate.yml) | Local-template helper that creates the environment/worker job matrix. The reviewed configured workload instead declares environment-specific stages. |
| Azure DevOps variable groups | `M365DSC-<Environment>-Secrets` supplies the selected environment's protected runtime values. |
| Azure DevOps Secure Files | `M365DSC-<Environment>-Secrets.Export.pfx` supplies the export certificate; its password is a secret variable. |
| Azure DevOps agent capabilities | `buildEnvironment` selects the appropriate worker for environment-specific jobs. A matching capability is not by itself proof of correct tenant/worker identity. |
| Azure DevOps deployment environments | Workload deployment jobs can use these resources, including any approvals/checks configured in Azure DevOps. They are distinct from environment aliases. |

Automated operator secrets remain in the KDBX operator database. Workers do not
open that database or receive its passphrase, and automated pipelines do not
provision or access Key Vault. See [Secret storage](SecretStorage.md).

**RSOP** means the resultant configuration after Datum inheritance and merging.
A **MOF** is the compiled DSC configuration consumed by the worker's DSC Local
Configuration Manager (LCM). The LCM stores its active configuration on the
worker; that persistent state is not an Azure DevOps pipeline artifact.

## 4. Input/output dependency map

| Pipeline | Inputs from another pipeline | Principal outputs | Who uses those outputs? |
| --- | --- | --- | --- |
| build | **None.** Reads the selected workload revision and its configuration. | `MOF_<Environment>` and `RSOP_<Environment>` artifacts. | Operators can inspect them. No other standard pipeline automatically downloads this standalone run's build artifacts. |
| export | **None.** Reads live tenant resources using export credentials. | `TenantConfig-<Environment>` artifacts: exported PS1 files, compiled export MOFs, and any successfully converted YAML. | **deltaReport** downloads these through its `exportPipeline` resource. Operators can inspect/review snapshots. |
| deltaReport | **export artifacts are required.** Needs the chosen source tenant and at least one destination snapshot. | `DeltaReport` artifact containing merged configurations and HTML reports. | Operators/report reviewers. No other standard pipeline consumes the report artifact. |
| push | **No prior build pipeline run required.** Downloads MOFs built inside this same push run. | Its own MOF/RSOP artifacts, applied tenant state, and persistent worker LCM configuration. | **reapply** and **test** use the LCM state, not the published push MOF artifact. Successful completion gates selected dependents in the parallel runner. |
| reapply | **Existing LCM configuration required**, normally established by a previous successful push or equivalent deployment on that worker. | Reapplied tenant state, status/logs, and existing LCM state. No fresh compiled-MOF artifact is produced. | **test** checks that state. Success can gate a selected test run in the parallel runner. |
| test | **Existing LCM configuration required** in the configured workload baseline. | Desired-state result, pipeline logs, and worker status events. | Operators and monitoring; inside push, stage success gates the next selected deployment environment. No standard pipeline consumes a test data artifact. |

All pipeline runs also produce a success/failure result. A runner can use that
result as a scheduling gate without transferring any artifact.

The parallel and sequential lab runners use separate workflow-name colors,
status badges, and stable environment colors (sorted configured environment
names use Cyan, Magenta, Blue, DarkCyan, DarkMagenta, then White; larger lists
repeat that palette). Environment names remain explicit in task-path labels.
Yellow indicates running or uncertain monitoring, DarkYellow pending/queued,
Green success, Red failure, and Gray canceled/skipped. Pending pipelines list
their required successful predecessors; monitoring retries explicitly flag stale
status. Impact badges mark push/reapply as **TENANT WRITE** and identify
build/export/report output that may be overwritten. **TENANT READ-ONLY** refers
only to tenant state: worker files/modules and generated outputs can still change.
These badges describe the standard workflows, not a guarantee for custom branch
implementations. Text labels remain readable without terminal color.

```text
Selected workload revision + desired YAML
  -> build standalone -> MOF/RSOP artifacts -> operator review
  -> push's own build -> same-run MOF artifact -> apply
                                                |
                                                v
                                     worker LCM + tenant state
                                       |                 |
                                       v                 v
                                    reapply             test
                                       |
                                       +---------------> test

Live tenants -> export snapshots -> deltaReport -> HTML reports
```

Export does not automatically rewrite the desired-configuration hierarchy.
Exported YAML remains export output unless an operator deliberately reviews and
integrates it. DeltaReport compares snapshots with one another; it is not an
automatic desired-YAML-versus-live-tenant reconciliation pipeline.

## 5. Detailed pipeline descriptions

### 5.1. M365DSC build

**Purpose:** verify that the selected desired configuration can be resolved and
compiled without applying it to tenants.

**Files:** [build.yml](../pipelines/build.yml),
[buildTemplate.yml](../pipelines/buildTemplate.yml), the `build` workflow,
configuration/compilation files listed above, and the shared credential template.

**Components:** module initialization -> configuration preparation/validation ->
RSOP generation -> DSC resource validation/compilation -> artifact publication.
The configured workload uses independent `Build<Environment>` stages.

**Inputs/configuration:** selected branch/revision, `poolName`, `environments`,
Datum hierarchy, node records, pinned modules, and hydrated environment values.

**Outputs/consumers:** publishes MOF and RSOP artifacts for each selected
environment. These are not an automatic input to a later push pipeline.
Compilation/resource failures fail the build; successful compilation does not
prove that deployment or live tenant tests will succeed.

### 5.2. M365DSC export

**Purpose:** capture the current live configuration of the resource types listed
in the export configuration.

**Files:** [export.yml](../pipelines/export.yml),
[exportDscTemplate.yml](../pipelines/exportDscTemplate.yml),
[ExportTenantData.ps1](../.build/Export/ExportTenantData.ps1),
`export`/`exportConvert` workflows, the export configuration, and credential files.

**Components:** initialize modules and export certificate -> export each selected
resource -> compile exported PS1 configurations -> attempt MOF-to-YAML conversion
-> publish `TenantConfig-<Environment>`.

**Inputs/configuration:** live tenant access, selected environments, export
application authentication, Secure File/PFX password, resource list, and workload
licensing flags. Resources for unavailable Exchange/SharePoint services are
skipped according to those flags. No prior push or build run is needed.

**Outputs/consumers:** deltaReport consumes the exported snapshots. YAML conversion
has `continueOnError: true`; an export run can succeed with usable PS1 exports even
when conversion fails. Check whether the particular output format you need exists.
Compiling an exported configuration is not the same as applying it.

### 5.3. M365DSC deltaReport

**Purpose:** compare exported tenants, choosing one snapshot as the source and
comparing it with every other exported tenant.

**Files:** [deltaReport.yml](../pipelines/deltaReport.yml),
[DeltaReport.ps1](../.build/Export/DeltaReport.ps1),
[DeltaReport.Helpers.ps1](../.build/Export/DeltaReport.Helpers.ps1), and the
`deltaReport` workflow. Its module initialization is a direct task.

**Components:** download `exportPipeline` artifacts -> initialize comparison
modules -> merge each tenant's resource configurations -> generate HTML reports
-> publish the `DeltaReport` artifact.

**Inputs/configuration:** pipeline resource `exportPipeline` points to
`M365DSC export`; `sourceTenant` must match a tenant folder in the downloaded
exports. `DeltaReportInputDirectory` points into the downloaded resource workspace.
At least two tenant snapshots are needed for a real comparison.

For a lab-only, reference-aware comparison, an administrator can run
[the reference scenario script](../lab/Azure/46%20Create%20Delta%20Report%20Reference%20Scenario.ps1)
once in each selected tenant. It creates a dedicated empty group, application,
service principal, and report-only Conditional Access policy. The script documents
permissions, confirmation, journaling, and manual cleanup. Export the tenants again
and select that export for deltaReport; inspect the reports to verify the result.
To process the configured Dev, Test, and Prod tenants in sequence, run the script
with `-AllConfiguredTenants`. It resolves their domains from `source/Global/Azure.yml`
using Microsoft Entra OpenID metadata before making changes and stops on failure.

**Outputs/consumers:** HTML reports and merged configuration files are for review;
no standard pipeline consumes them. The task fails for missing exports, missing
source tenant, no destination tenant, or failed report generation. It does not
repair drift or query the tenants again.

The local template additionally offers `createSyntheticDestination` and
`anonymizeTenantIdentifiers`. Synthetic mode changes copies of exports only and
does not create a tenant or provide a deployable baseline. Anonymization maps
configured tenant identifiers to environment aliases; it does not require vault
access. Those options are not parameters of the reviewed configured baseline.

**Artifact-version caution:** the pipeline resource has `trigger: none`, so an
export completion does not automatically queue a report. Neither menu runner
explicitly supplies the exact export run ID as its pipeline-resource version.
Waiting for an export to succeed is a scheduling gate, not an artifact-version
pin. Verify the report run's selected export resource, especially when concurrent
exports or different branches are in use.

### 5.4. M365DSC push

**Purpose:** deploy the desired configuration from the selected workload revision.

**Files:** [push.yml](../pipelines/push.yml),
[buildTemplate.yml](../pipelines/buildTemplate.yml),
[startDscTemplate.yml](../pipelines/startDscTemplate.yml),
[testDscTemplate.yml](../pipelines/testDscTemplate.yml),
`build`/`startConfiguration`/`testConfiguration` workflows,
[DscConfigurationTasks.ps1](../.build/DscConfigurationTasks.ps1), and
[Start-LocalDscConfiguration.ps1](../pipelines/scripts/Start-LocalDscConfiguration.ps1)
where the local compatibility hook has been published.

**Components:** build MOFs/RSOP -> download the selected environment's MOF from
the **current run** -> initialize deployment modules -> apply configuration with
LCM -> test desired state.

**Inputs/configuration:** selected desired YAML and node records, branch/revision,
pool/environment selection, LCM credentials, intended worker identity, and any
deployment-environment approvals. It does not download a standalone build run.

**Outputs/consumers:** establishes persistent worker LCM configuration and applies
tenant state. Reapply and test depend on that persistent baseline. Deployment or
validation failure prevents dependent promotion; failed runs may have applied
some changes already, so failure is not an automatic rollback.

The reviewed entry point has CI triggers for `main` (excluding changes limited
to `CHANGELOG.md`) and qualifying `v*` tags without a hyphen. Other branches can
be queued manually. Branch selection and environment selection are independent.

### 5.5. M365DSC reapply

**Purpose:** enact the worker's stored configuration again, for example after
drift. It does not incorporate newly edited desired YAML.

**Files:** [reapply.yml](../pipelines/reapply.yml),
[initTemplate.yml](../pipelines/initTemplate.yml),
[startExistingDscTemplate.yml](../pipelines/startExistingDscTemplate.yml),
[testDscTemplate.yml](../pipelines/testDscTemplate.yml), and the
`StartExistingDscConfiguration` direct task.

**Components:** initialize modules -> `Start-DscConfiguration -UseExisting` ->
test existing desired state.

**Inputs/configuration:** existing LCM configuration on each selected worker,
environment/pool selection, runtime credentials, and deployment checks. A
previous run's MOF artifact sitting in Azure DevOps is not enough: the selected
worker must actually have the configuration.

**Outputs/consumers:** repairs tenant state according to that stored baseline;
test subsequently checks it. No new MOFs are compiled or downloaded. Use push,
not reapply, when intending to deploy a changed Git definition.

The configured existing-configuration deployment template depends on its own
environment's initialization stage. It does not implement push's
Test -> Dev -> Prod promotion gates. Some validation ordering relies on Azure
DevOps's default previous-stage dependency rather than explicit same-environment
deployment links.

### 5.6. M365DSC test

**Purpose in the configured workload:** inspect desired state without repairing it.

**Files:** [test.yml](../pipelines/test.yml) and its workload counterpart,
[initTemplate.yml](../pipelines/initTemplate.yml),
[testDscTemplate.yml](../pipelines/testDscTemplate.yml),
the `testConfiguration` workflow, and the workload
status helpers. Remember that the linked local entry point is the deploying variant.

**Components:** initialize modules -> `Test-DscConfiguration` through the workload
status helper -> record status/events -> fail if resources are not in desired state.

**Inputs/configuration:** an existing LCM baseline, selected workers/environments,
and runtime credentials needed to check the configured resources. It does not
compile the latest repository YAML or consume a build artifact.

**Outputs/consumers:** test result and logs; no standard data artifact. In a push
run, successful environment validation can gate the next environment's deployment.
A failed test detects drift; it does not repair it. Run reapply to enact the
existing baseline, or push to deploy an updated baseline.

For the local deploying variant, treat test as a write operation: it builds
fresh artifacts, applies them, and invokes deployment validation. Always confirm
which variant the selected hosted branch contains.

## 6. Dependencies and orchestration

### 6.1. Four different dependency mechanisms

1. **Task order:** a build workflow lists the tasks it needs and their order.
2. **Intra-run stage dependencies:** YAML `dependsOn` controls stages in one run.
   Same-run artifact downloads, such as push's MOF download, are part of this scope.
3. **Cross-run data/state dependencies:** deltaReport needs export artifacts;
   reapply/test need persistent LCM state. These are not interchangeable.
4. **Runner scheduling:** operator scripts wait for selected pipeline runs to
   succeed before queueing selected dependents. This is not a universal trigger.

### 6.2. Parallel menu runner

Both menu runners poll the Azure DevOps build timeline as well as run status.
The console shows finished/total stage counts and active
`stage > job > task` paths, including agent names when available. Concurrent
environment jobs are shown separately. Status is printed when it changes rather
than repeating an identical `inProgress` line every poll. Before timeline records
appear, the monitor explicitly shows that it is waiting for details.
Timeline-access failures produce a warning and an unavailable-details status;
they do not imply that the pipeline failed or bypass dependency gates.

[Run Pipelines In Parallel.ps1](../lab/Azure/41%20Run%20Pipelines%20In%20Parallel.ps1)
enforces the following graph within one invocation when the relevant pipelines
are selected:

```text
export ---------> deltaReport

push -----------> reapply -----------> test
  +----------------------------------> test

build: independent
```

Only selected predecessors are scheduling dependencies. If a selected predecessor
fails or cannot be confirmed successful, its dependents are not queued.
Independent operations can run concurrently.

If selected Azure DevOps pipeline definitions are missing, both runners list the
missing and remaining selections and require explicit approval before continuing.
They stop if a missing selected pipeline is a prerequisite of a remaining one.
Configuration-only setup does not create a definition for missing upstream YAML;
select a branch containing the YAML and rerun DevOps setup to include it.

Selecting deltaReport alone requires an existing usable export. Selecting reapply
or test alone requires an existing LCM baseline; the runner does not silently
queue an unselected export or push. The guards do not cover separate menu
invocations, manual runs, scheduled runs, or CI triggers. Avoid overlapping
configuration writes against the same tenant/worker.

### 6.3. Sequential menu runner

[Run Pipelines Sequentially.ps1](../lab/Azure/41%20Run%20Pipelines%20Sequentially.ps1)
runs the supplied pipeline names in the supplied order and stops on failure.
Its default order is:

```text
build -> export -> deltaReport -> push -> reapply -> test
```

This is a convenience sequence, not a requirement to run all six. The standalone
build duplicates compilation that push performs itself. Custom order is not
automatically rearranged into the parallel runner's dependency graph.

### 6.4. Environment promotion in the configured push pipeline

Build stages have no cross-environment dependencies. Deployment requires the
same environment's successful build and, when selected, the preceding
environment's successful validation:

```text
BuildTest ----> StartConfigTest ----> TestConfigTest
                                          |
BuildDev ---------------------------------+--> StartConfigDev --> TestConfigDev
                                                                     |
BuildProd -----------------------------------------------------------+--> StartConfigProd --> TestConfigProd
```

The test template adds its explicit same-environment deployment dependency when
the pipeline definition name ends with `push`; keep that condition in mind when
renaming pipeline definitions.

The configured promotion order is **Test -> Dev -> Prod**, not Dev -> Test -> Prod.
The preceding-environment dependency is included only when that environment is
also selected. Prod alone does not require Dev/Test; Test plus Prod without Dev
does not create a direct Test -> Prod gate. Selecting fewer environments changes
the graph rather than automatically inserting missing stages.

Do not assume this promotion graph applies to build, export, standalone test,
reapply, or the local matrix templates.

## 7. Safe operating guidelines

### Choose the operation by intent

| Intent | Pipeline choice |
| --- | --- |
| Check whether desired configuration compiles, without applying it | build. |
| Capture and compare current tenants | export, then deltaReport using the intended export resource version. |
| Deploy a new desired Git definition | push; no separate build run required. |
| Check drift against the already-applied baseline | Configured read-only test. |
| Repair drift using the already-applied baseline | reapply, then test. |

Before applying anything, verify provisioning, worker availability, agent
capabilities, tenant binding, credentials, the selected hosted branch/revision,
and deployment-environment approvals. A completed bootstrap checkpoint is not
a live worker-health check.

### Environment selection is not inherited from YAML preview

The management menu accepts Enter as all configured environments for
environment-aware operations, including YAML preview. YAML preview compiles
pipeline YAML only; it does not queue runs or set the parameters of later runs.

The current sequential/parallel runners select pipeline names and a hosted branch
but **do not send an `environments` template-parameter override** when queueing.
The reviewed configured workload defaults include Dev, Test, and Prod. Therefore,
choosing push through those runners is not a Test-only deployment.

For a Test-only deployment, open the Azure DevOps **Run pipeline** form, select
the intended branch, and explicitly select only **Test** under **Environments**.
Inspect the resulting stages before approving deployment. The `test` pipeline
name does not select the Test environment.

### Check artifacts and persistent state separately

- Confirm the export resource run/version before trusting a delta report.
- Confirm that the worker has an applied LCM baseline before reapply/test.
- Confirm that push downloads its own current-run environment MOF.
- Do not treat an older export as a fresh live comparison or a successful build
  as proof of a successful deployment.
- MOFs, exports, merged configurations, and reports can contain sensitive tenant
  configuration or credential material. Restrict artifact access; do not publish
  them publicly or commit generated secret-bearing files.
- Use the selected workload's YAML and templates as the final authority when
  their behavior differs from this documented baseline.

## Related documentation

- [Getting started: pipeline execution](GettingStarted.md#15-running-the-pipeline)
- [Azure lab management and pipeline runners](GettingStarted%20Azure.md)
- [Architecture and workload ownership](Architecture.md)
- [Secret storage and credential delivery](SecretStorage.md)
- [Configured workload findings and repair history](ConfiguredWorkloadFixes.md)
