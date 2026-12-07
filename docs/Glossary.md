# Project glossary

Use these names consistently in documentation, script help, comments, and
user-facing messages. For project locations, qualify hosted **repositories** by
their role; a **checkout** is a local working copy. Neither is a script or a
pipeline run.

**[Orchestrator/Bootstrapper](#orchestrator-bootstrapper)** is the combined name for the operator-side project
copy and its provisioning tooling. Use the complete name for that location;
**Bootstrap** remains the provisioning workflow, and **Management launcher**
remains its menu entry point.

**[Microsoft365Dsc](#microsoft365dsc)** names the configured GitHub repository in this glossary. It
is distinct from the **Microsoft365DSC** PowerShell module used by the DSC workload.

## Repositories and project locations

| Canonical term | Meaning |
| --- | --- |
| <a id="orchestrator-bootstrapper"></a>**Orchestrator/Bootstrapper** | The operator's local working copy of this project. Provisioning scripts, provisioning helpers, operator settings, and provisioning dependencies run from here. It is not the workload checkout, even if both contain similar files. |
| <a id="microsoft365dsc"></a>**Microsoft365Dsc** | The GitHub repository configured by `GitHubRepositoryUrl` in the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper)'s [ProjectSettings.yml](../source/Global/ProjectSettings.yml). Its selected branch supplies the DSC workload imported into Azure DevOps. It can be a fork and need not be the GitHub repository behind the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper). |
| **Azure DevOps workload repository** | The hosted Git repository on Azure DevOps identified by `OrganizationName`, `ProjectName`, and `RepositoryName`. It is where the DSC workload is imported from **[Microsoft365Dsc](#microsoft365dsc)**  and setup-generated workload configuration applied using the **[Orchestrator/Bootstrapper](#orchestrator-bootstrapper)** commits. Pipeline definitions reference this final Azure DevOps repository. |
| **Azure DevOps workload repository checkout** | The operator-side local working copy of the **Azure DevOps workload repository** at `LocalPath`. **[Orchestrator/Bootstrapper](#orchestrator-bootstrapper)** uses it to synchronize workload content and publish workload configuration. **[Orchestrator/Bootstrapper](#orchestrator-bootstrapper)** does not execute provisioning scripts from it. |
| **GitHub source checkout** | The separate local working copy of [Microsoft365Dsc](#microsoft365dsc) at optional `GithubLocalPath`. Bootstrap and `import` synchronize its selected branch and public configuration from the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper), without automatically committing or pushing its local edits. It is not the Azure DevOps workload repository checkout or a provisioning-script source. |
| **Pipeline workspace** | The job's working directory on an Azure DevOps agent, populated by that job's checkout and artifact-download steps. Workload scripts run here. It is not the operator-side workload checkout at `LocalPath`. |
| **Workload root** | The DSC workload component directory inside a workload repository or checkout. `workloadRoot` in [M365Dsc.Workload.json](../M365Dsc.Workload.json) selects `.` or a nested directory; it is not another repository or checkout. |
| **Workload branch** | The branch of the DSC workload selected for synchronization or execution. Bootstrap selects it from [Microsoft365Dsc](#microsoft365dsc); standalone pipeline runners select it from the Azure DevOps workload repository. Never infer it from the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper)'s branch. |

The content flow is:

- [Microsoft365Dsc](#microsoft365dsc) supplies the content imported into the Azure DevOps workload repository.
- Optional `GithubLocalPath` provides a separate GitHub source checkout for reviewing synchronized public configuration locally; publishing its edits to GitHub is manual.
- The Azure DevOps workload repository synchronizes with the workload checkout (`LocalPath`; operator-side synchronization/publication).
- Pipeline jobs check out the Azure DevOps workload repository into the pipeline workspace (agent-side job execution).

The [Orchestrator/Bootstrapper](#orchestrator-bootstrapper) runs provisioning and manages this flow; it is not an
alias for any of those locations. Provisioning changes can run locally without
first being published to [Microsoft365Dsc](#microsoft365dsc).

## Components and execution

| Canonical term | Meaning |
| --- | --- |
| **Provisioning** | The component that prepares the operator machine, KDBX credentials, tenant applications, Azure resources, Azure DevOps resources, and worker VMs, and manages their lifecycle. Its scripts run from the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper). |
| **DSC workload** | The component that builds, exports, compares, tests, applies, or reapplies Microsoft 365 desired configuration. It owns pipeline templates, workload scripts, DSC configuration, and runtime dependencies. |
| **Management launcher** | [Start-Azure-Lab-Bootstrapper.ps1](../Start-Azure-Lab-Bootstrapper.ps1), which opens the management menu or lists operations. Despite its filename, it is not the bootstrap itself. |
| **Management menu** | The interactive catalog of provisioning, validation, pipeline, and worker lifecycle operations opened by the management launcher. Choosing one operation does not run its prerequisites automatically. |
| **Bootstrap** | The resumable full-provisioning workflow in [Start Azure Lab.ps1](../lab/Start%20Azure%20Lab.ps1), also available as the `bootstrap` management-menu operation. It does not apply DSC configuration to tenants. |
| **Provisioning script** | An operator-side script that performs provisioning or management. Run the version in the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper), not a similarly named file in the workload checkout. |
| **Provisioning helper** | A function or module used by provisioning scripts, such as [AzHelpers.psm1](../lab/Azure/AzHelpers.psm1). It is not a workload runtime dependency merely because a workload repository contains a copy. |
| **Workload script** | A build, export, comparison, deployment, or validation script owned by the DSC workload. Pipeline jobs execute the selected hosted workload revision in their pipeline workspace. |
| **Workload contract** | The versioned configuration interface declared by `M365Dsc.Workload.json`. It defines the workload root and supported credential delivery, not a shared provisioning implementation. |
| **Legacy adapter** | The compatibility path for a workload repository without a workload contract. It adapts recognized workload assets while preserving ownership boundaries; it is not permission to provision from the workload checkout. |
| **Pipeline definition** | The Azure DevOps configuration that binds a pipeline name to workload YAML, a repository, a branch, and an agent pool. It is not an execution of that pipeline. |
| **Pipeline run** | One execution of a pipeline definition at a selected workload revision. Queueing it does not mean it completed successfully. |
| **Pipeline template** | A reusable Azure DevOps YAML stage, job, or step definition. It is a constituent of a pipeline, not another runnable pipeline. |
| **Build workflow** | A named suite of Invoke-Build tasks declared under `BuildWorkflow` in `build.yaml`. A pipeline can invoke several workflows, and several pipelines can reuse one workflow. |
| **Build task** | One named PowerShell unit of build/runtime work, declared in `.build` or imported task libraries. A pipeline may call a task directly without a workflow alias. |

See [Architecture](Architecture.md) for the full component and compatibility rules.

## Machines, configuration, and credentials

| Canonical term | Meaning |
| --- | --- |
| **Operator** | The person running provisioning and management from the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper). |
| **Worker VM** | The machine that hosts an Azure DevOps agent and the DSC Local Configuration Manager. Stopping it is not the same as unregistering its Azure DevOps agent. |
| **Azure DevOps agent** | The software process that runs pipeline jobs on a machine. It is not the VM, an agent pool, or a tenant. |
| **Agent pool** | The Azure DevOps collection of agents from which jobs select an execution agent. `AgentPoolName` configures the pool. |
| **Environment** | A configured alias such as `Dev`, `Test`, or `Prod`, mapping desired configuration to a tenant and its worker resources. An Azure DevOps environment is a separate deployment resource; qualify it as **Azure DevOps environment**. |
| **Tenant** | The Microsoft Entra ID / Microsoft 365 tenant being managed. It is not an environment alias, an Azure subscription, or an Azure DevOps organization. |
| **Azure subscription** | The Azure resource and billing scope selected for an environment's worker infrastructure. |
| **Public configuration** | Non-secret YAML configuration permitted in source control. Operator settings live in the [Orchestrator/Bootstrapper](#orchestrator-bootstrapper); matching values fill existing workload template properties without changing their schema. Existing workload identifier fields can use public KDBX metadata, but credential fields retain placeholders backed by protected delivery. |
| **KDBX operator database** | The encrypted operator/recovery credential store configured by `SecretStorePath`. It stores credentials and discovered runtime identifiers, not a second authoritative copy of public configuration. Workers never open it or receive its passphrase. |
| **Credential delivery** | Publishing the scoped credentials workers need through Azure DevOps secret variable groups, approved Secure Files, or protected VM Run Command parameters. It is not access to the KDBX operator database. |
| **Secret backend** | The operator-side storage implementation selected by `SecretStorage` / `SecretBackend`; KDBX is the only supported implementation. It is distinct from worker credential delivery. |
| **Hydration** | Loading credentials or discovered identifiers into an in-memory configuration object. Hydration does not write those values back to public YAML. |
| **Bootstrap checkpoint** | The saved progress and configuration identity of a bootstrap deployment. Completion is recorded evidence, not a live resource-health check. |
| **Build artifact** | Output produced by a workload build or pipeline run, such as MOF, RSOP, or export files. It is not a repository checkout or the KDBX operator database. |
| **DSC Local Configuration Manager (LCM)** | The worker-side component that applies and monitors compiled DSC configuration. The `Lcm` application identity is a credential identity used by that work, not the LCM process itself. |
| **Application identity** | An application registration and its runtime authentication material, with a configured role such as Setup, LCM, or Export. It is not an Azure DevOps agent or the LCM process. |
| **DSC node** | A configuration-data record used to compile a node-specific MOF. In this workshop it normally targets a worker VM; the record is not the VM or tenant itself. |

## Names to replace

Use the canonical name instead of these ambiguous alternatives in new or updated
project prose. Existing filenames, parameters, function names, operation IDs,
Azure DevOps YAML keys, and quoted external output keep their exact spelling.

| Avoid as a synonym | Use instead |
| --- | --- |
| Source checkout, provisioning checkout, development root | [Orchestrator/Bootstrapper](#orchestrator-bootstrapper) |
| Imported checkout, imported Azure DevOps checkout, pipeline checkout, Azure DevOps clone | Workload checkout, when referring to the operator-side `LocalPath` copy |
| GitHub pipeline source, pipeline source repository, upstream import source | [Microsoft365Dsc](#microsoft365dsc) |
| Hosted workload repository, pipeline repository | Azure DevOps workload repository, when referring to the hosted repository |
| Imported scripts | Workload scripts, or provisioning scripts in the workload checkout if discussing copies that must not run |
| Provisioning stream | Provisioning |
| Pipeline/DevOps workload stream, workload stream | DSC workload |
| Bootstrapper, launcher | Bootstrap or management launcher, according to the actual operation |
| Operator store, operator database, recovery database | KDBX operator database |
| Agent VM, build-agent VM, VM agent | Worker VM for the machine; Azure DevOps agent for the software |
| Source checkout in a pipeline job | Pipeline workspace, or the exact `checkout: self` step when discussing YAML |

This glossary standardizes names, not execution behavior. Historical reports and
external product names may retain their original wording when explicitly quoted.
