# M365DscWorkshop - Controlling your Entra ID and Microsoft 365 with DSC

## Terminology at a glance

| Term | Meaning |
| --- | --- |
| **[Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper)** | The operator's local working copy used to run provisioning. |
| **[Microsoft365Dsc](docs/Glossary.md#microsoft365dsc)** | The GitHub repository selected by `GitHubRepositoryUrl`. |
| **Azure DevOps workload repository** | The hosted repository that supplies pipeline revisions. |
| **Workload checkout** | Its operator-side local working copy at `LocalPath`, used for synchronization and publication. |
| **Pipeline workspace** | The agent-side job directory where workload scripts execute. |
| **Provisioning / DSC workload** | Platform setup and management / desired tenant configuration operations. |
| **Management launcher / bootstrap** | The management-menu entry point / the resumable full-provisioning workflow. |

**The [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper) and workload checkout are different locations.**
Use the [project glossary](docs/Glossary.md) for the canonical names, definitions,
and distinctions used throughout this repository and its documentation.

## Where do we come from?

### The [DscWorkshop](https://github.com/dsccommunity/DscWorkshop)

The [DscWorkshop](https://github.com/dsccommunity/DscWorkshop) blueprint was started in 2017. The main purpose of the project was and still is to collect the best practices developed by the DSC community over the past several years. The [DscWorkshop](https://github.com/dsccommunity/DscWorkshop) is primarily for managing on-premises or cloud-hosted server infrastructure.

To understand the concepts and tools used here, please also refer to the [DscWorkshop](https://github.com/dsccommunity/DscWorkshop), especially its [exercises](https://github.com/dsccommunity/DscWorkshop/tree/main/Exercises), which provide a quick but comprehensive introduction.

### [Microsoft365DSC - Your Cloud Configuration](https://microsoft365dsc.com/)

[Microsoft365DSC - Your Cloud Configuration](https://microsoft365dsc.com/) provides almost 300 DSC resources to manage Microsoft Entra ID, Exchange Online, SharePoint Online, Teams, and many more services. This project combines the power of [Microsoft365DSC - Your Cloud Configuration](https://microsoft365dsc.com/) and the [DscWorkshop](https://github.com/dsccommunity/DscWorkshop).

### What you get

Like DscWorkshop, M365DscWorkshop provides robust, scalable tooling for managing Azure tenants with DSC and keeping their configuration in source control.

The concept supports managing one or multiple Azure tenants. The configuration data for the tenants is managed in a [Datum](https://github.com/gaelcolas/Datum) YAML file hierarchy. This solution is an ideal way to keep tenants for Dev, Test, and Production in sync. The hierarchical configuration data allows defining a baseline intended for all tenants. This baseline can be customized at a higher level in the hierarchy, for example, to relax security settings in the Dev tenant.

Most automation systems are supported. Azure DevOps is preferred for easy integration with Azure security. The solution supports self-hosted build agents with a user-assigned managed identity or Microsoft-hosted agents with certificate authentication.

![Overview](docs/Overview-Push%20Mode.drawio.svg)

### Getting Started

To get started, please refer to the [technical guide](./docs/readme.md).

See the [pipeline and workflow guide](./docs/PipelineWorkflows.md) for the six
pipelines, their files/configuration, input/output consumers, and dependency graphs.

For Azure lab management, run `.\Start-Azure-Lab-Bootstrapper.ps1` from the [Orchestrator/Bootstrapper](docs/Glossary.md#orchestrator-bootstrapper).
The [Azure management menu guide](./docs/GettingStarted%20Azure.md#azure-lab-management-menu)
covers setup, validation, pipelines, worker lifecycle, and cleanup operations.

Automated workflows use KDBX operator storage and Azure DevOps secret delivery
only. The separate manual Key Vault walkthrough remains available in the docs.

Provisioning and DSC workloads communicate through an optional versioned workload
contract, while repositories with the existing flat layout remain supported.
See [component ownership and legacy compatibility](./docs/Architecture.md).

For the consolidated contributor and operator rules, see
[Repository Operating Rules](./RepositoryRules.md).
