# 1. Putting Azure Tenants under Source Control

## Terminology at a glance

| Term | Meaning |
| --- | --- |
| **[Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)** | The operator's local working copy used to run provisioning. |
| **[Microsoft365Dsc](Glossary.md#microsoft365dsc)** | The GitHub repository selected by `GitHubRepositoryUrl`. |
| **Azure DevOps workload repository** | The hosted repository that supplies pipeline revisions. |
| **Workload checkout** | Its operator-side local working copy at `LocalPath`, used for synchronization and publication. |
| **Pipeline workspace** | The agent-side job directory where workload scripts execute. |
| **Provisioning / DSC workload** | Platform setup and management / desired tenant configuration operations. |
| **Management launcher / bootstrap** | The management-menu entry point / the resumable full-provisioning workflow. |

**The [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) and workload checkout are different locations.**
The [project glossary](Glossary.md) is the authoritative terminology reference.

This project uses Infrastructure as Code (IaC) and DevOps concepts to put Azure Tenants under source control. The configuration of all Azure services is stored in Yaml files which are secured by a Git Repository.

This concept allows multiple tenants to be set up identically or, if necessary, each tenant to be configured with controlled deviation.

## 1.1. Technical Summary

See the [pipeline and workflow guide](PipelineWorkflows.md) for each pipeline's
components, configuration, inputs, outputs, consumers, and dependency graphs.
It distinguishes the configured workload from local templates and explains
artifact dependencies, persistent LCM state, and environment promotion.

## 1.2. Technologies / Products Used

These are the top project that M365DscWorkshop is based on:

Project Name | Project Description
--- | ---
[DscWorkshop](https://github.com/dsccommunity/DscWorkshop) | The DscWorkshop is the blueprint for this project where all the threads come together.
[Datum](https://github.com/gaelcolas/Datum) | Datum is used to manage configuration data in a hierarchy adapted to the business context.
[Pester](https://pester.dev/) | Pester is a testing framework to verify the configuration data, the code as well as the outcome after enacting the configuration.
[Sampler](https://github.com/gaelcolas/Sampler) | Enables robust build and release pipelines for most involved open-source projects.
[Microsoft365DSC](https://microsoft365dsc.com/) | This project does the regular work and puts the configuration data and guidelines into practice.

For all other dependencies, please refer to the file [RequiredModules.psd1](/RequiredModules.psd1).

## 1.3. Technical Requirements

This walk through this guide and adapt the project, you need:

- One or more Azure Tenant(s) to manage.
- An Azure DevOps organization hosting this code.
- A virtual machine running on Azure for each tenant you want to manage. This virtual machine read the configuration and applies it to the specified tenant.

## 1.4. Getting started

> :information_source: For an introduction into the principles and patters of the [DscWorkshop](https://github.com/dsccommunity/DscWorkshop), please refer to the [Exercises](https://github.com/dsccommunity/DscWorkshop/tree/main/Exercises). When you have done these exercises, the following steps will make much more sense.

To get started, you just need an Azure tenant and your personal computer. The steps in short are:

1. Fork the project or put it into your own code management solution.
2. Clone your project to your development machine.
3. Set the Azure tenant details in the configuration data.  
4. Build the Artifacts.
5. Run the deployment scripts in the [lab](../lab/) folder.

Choose the setup guide for your preferred lab-agent provisioning path:

- [Azure-provisioned lab agents](GettingStarted%20Azure.md) uses Azure PowerShell and Bicep to create worker VMs without AutomatedLab.
- [The existing getting started guide](GettingStarted.md) covers the standard setup and its supported provisioning options.
