# Configured workload owner handoff

Terms follow the [project glossary](Glossary.md). A job's `checkout: self` step
populates its pipeline workspace, not the operator-side workload checkout.

## Scope and evidence

This report distinguishes workload defects from optional compatibility support,
normal deployment configuration, and external dependency bugs. A development-only
workaround is not evidence that the configured workload has received it.
[Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned orchestration findings are recorded separately and are not
configured-workload owner repair requests.

The configured workload is a legacy flat-layout repository imported from
`AhmedMahmoudMS/Microsoft365DscWorkshop`. Temporary adaptations are owned by the
[Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) and published to the configured Azure DevOps branch; the
GitHub upstream is not modified. Workload templates declaring contract v1 remain
workload-owned and are not rewritten by the legacy adapter.

WL-001 was published on 2026-12-02 and its hosted source was verified. Subsequent
operator screenshots confirm a populated pipeline workspace and build-script startup
in the affected deployment jobs. Direct build API inspection remains unavailable;
the screenshots do not establish the executed commit SHA.
Local tests, hosted YAML compilation, pipeline workspace population, and DSC validation are
separate evidence levels; none should be substituted for another.

## WL-001 delivery and runtime verification

- **Published branch:** `ahmed/deltareport-2x` in the configured Azure DevOps
  workload repository.
- **Published commit:** `86645c517983e97314d2ed1e77bfe22fc36702b4`.
- **Configuration flow:** The existing [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) configuration helper generated
  the changes in an isolated clean worktree. Each selected template differed by
  exactly one checkout insertion and matched the already-present target edit.
  Only those three paths were committed. An equivalent newer remote repair was
  merged without rewriting history, then the result was pushed without force.
  The unrelated export-template formatting edit was preserved.
- **Local verification:** 39 focused Pester tests passed across
  `UnifiedPipelineCredentials.Tests.ps1` and `WorkloadContract.Tests.ps1`.
  PowerShell parser and whitespace checks passed.
- **Hosted source verification:** Azure DevOps Git APIs returned all three
  templates at the published commit. Each deployment step list began with
  `checkout: self`.
- **Blocked verification:** The cached repository credential returned HTTP 401
  for the build API. The assistant did not perform a hosted YAML preview or queue
  a live test run. No pipeline success or downstream DSC repair is claimed.
- **Subsequent operator results:** The operator's parallel-run summary reported
  build 423, export 424 and deltaReport 428 succeeded; push 425, reapply 426 and
  test 427 failed. The summary alone did not identify the failing task's cause.
- **Runtime verification from operator screenshots:** Run 427 shows successful
  checkout, execution of the build script and `TestDscConfiguration`, and a report
  of one resource outside desired state. Runs 425 and 426 likewise show successful
  checkout and build-script startup. The missing-source-script failure is resolved
  in the displayed jobs; the pipelines have separate downstream failures. These
  screenshots display production jobs, not an isolated non-production verification.
- **Latest inspection attempt:** Read-only retrieval of run 427's timeline also
  returned HTTP 401. Operator screenshots now supply the previously missing task
  evidence, but do not expose the exact source commit or complete worker stack.

From an authenticated interactive development PowerShell session, use the normal
credential flow for any further isolated verification:

```powershell
& '.\lab\Azure\21 Test Pipeline YAML.ps1' `
    -PipelineBranch 'ahmed/deltareport-2x' -EnvironmentName Test
```

Then run only **test**, selecting the same branch and only the **Test**
environment in Azure DevOps. Do not select all environments or queue push and
reapply concurrently. Confirm that the deployment job checks out source and its
PowerShell task enters the build script. Record any later DSC state failure
separately from WL-001; it does not by itself mean the checkout repair failed.

## WL-001 - Missing checkout step in deployment jobs

- **Category:** Confirmed workload defect.
- **Affected workload:** Legacy test, push and reapply deployment templates that
  run a local `build.ps1` without an explicit checkout.
- **Reproduction:** In test run 421, the validation task failed with an invalid
  file path ending in `s\build.ps1`. Deployment jobs do not check out source
  automatically. A job that happens to inherit old agent files can conceal this.
- **Temporary implementation:** Development
  `lab/Azure/PipelineConfiguration.ps1`, in
  `Set-M365DscPipelineCredentialNodes`, tracks deployment-job scope and inserts
  `checkout: self` before the steps only when a `PowerShell@2` task explicitly
  references `build.ps1`, `./build.ps1`, or `.\build.ps1` and there is no explicit
  checkout. Existing checkout settings, including `none` and another repository,
  are preserved. Ordinary jobs and contract-aware templates are unaffected.
- **Validation evidence:** The 39-test run and pinned hosted source inspection
  passed, as detailed above. Operator screenshots now confirm actual checkout and
  task startup in runs 425-427. A separate service preview was not performed, and
  overall pipeline/tenant convergence is not claimed.
- **Permanent owner-side change:** Add an explicit `checkout: self` step before local
  script tasks in the affected deployment jobs. Preserve any intentional custom
  checkout path and make task paths agree with it.
- **Removal condition:** Owner source contains the checkout, the imported branch
  retains it, and an isolated test run verifies the populated pipeline workspace
  and task startup. The legacy adapter can then be removed after supported
  legacy versions no longer need it; until then it must remain idempotent.

## WL-002 - Push deployment does not download compiled MOF artifacts

- **Category:** Confirmed workload defect, separate from WL-001 and DEP-001.
- **Reproduction:** Push run 425 successfully built environments and checked out
  deployment source, then `StartDscConfiguration` failed because the expected
  `output\MOF\<environment>` directory did not exist in that deployment workspace.
  The workload build template publishes `MOF_<environment>` from its MOF output
  root. The push deployment template has `download: None` and no explicit MOF
  download. A checkout step does not transfer generated output from a build job.
- **Temporary implementation:** Development `lab/Azure/PipelineConfiguration.ps1`
  now adds `DownloadPipelineArtifact@2` immediately before a legacy deployment
  job's local build-script call to `startConfiguration` or
  `StartDscConfiguration`, only when no MOF, all-artifact or dynamically named
  download is already declared. Existing download settings are preserved.
  An unrelated artifact download does not suppress the missing MOF handoff.
  Repeat configuration does not add another download. Ordinary jobs and
  contract-aware templates are unaffected.
- **Artifact handoff:** Download the selected environment's
  `MOF_$(BuildEnvironment)` artifact from the **current push run** to
  `$(System.DefaultWorkingDirectory)\output\MOF`. Do not use the unrelated standalone
  build run or append the environment directory twice: the published MOF root
  already contains the environment directory expected by the deployment task.
- **Validation evidence:** Run 425's screenshot and inspection of the configured
  build/deployment templates establish the missing handoff. All **47 local
  regression tests** in `UnifiedPipelineCredentials.Tests.ps1` and
  `WorkloadContract.Tests.ps1` pass. They cover download placement and inputs,
  repeat-configuration idempotence, preservation of existing download settings,
  unrelated downloads, and exclusion of reapply, state-validation, ordinary jobs
  and contract-aware templates. Azure DevOps calls in these tests are mocked;
  their YAML-preview messages are not evidence of hosted compilation. PowerShell
  parser and whitespace checks also pass.
- **Publication evidence:** Published commit
  `e00c4de699c1377d8cd612df0396a132a727ef22` to the configured Azure DevOps
  repository's `ahmed/deltareport-2x` branch. It changes only
  `pipelines/startDscTemplate.yml`, adding six lines. An isolated clean worktree
  reproduced the template through the existing [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) configuration helper,
  and repeat configuration produced the same file. Azure DevOps Git API
  retrieval at that commit matched the verified generated template. The unrelated
  local export-template edit was preserved and excluded from publication.
- **Runtime evidence:** The operator's screenshot of push run **429**
  (`20261202.4`) shows successful checkout and the new compiled-MOF download in
  the **Prod** deployment. DSC then reaches `AADGroupsSettings.Set`, rather than
  failing on a missing MOF directory. This confirms the handoff progresses past
  the original failure in that deployment; it does not establish success for
  other environments or the whole pipeline. The screenshot does not independently
  identify the exact source commit. The assistant did not queue this run.
- **Live validation still required:** A successful downstream DSC deployment and
  clean-workspace, non-production confirmation remain outstanding. Run push alone
  against a non-production environment from the published branch.
  Do not run push, reapply and state validation concurrently against the same
  worker/tenant. A subsequent AADGroupsSettings failure remains DEP-001, not
  evidence that this artifact handoff failed.
- **Permanent owner-side change:** Explicitly download the current run's correct
  MOF artifact into the path consumed by deployment, and fail clearly if the
  environment's compiled MOF is absent. Do not rely on another job's agent or
  retained workspace files.
- **Removal condition:** Owner templates implement the artifact handoff and a
  clean-workspace, non-production push confirms the correct compiled MOF is
  available before DSC starts. Then retire any temporary legacy-adapter injection
  after supported legacy versions no longer require it.
- **Scope exclusions:** Reapply uses the LCM's existing configuration and does
  not need this new-build MOF download. Run 427's state-validation failure is not
  evidence of the missing-MOF error.

## COMP-001 - Authorized pipeline credential delivery and runtime hooks

- **Category:** Compatibility feature, not proof of an upstream defect.
- **Reproduction:** A legacy workload without the native Azure DevOps credential
  interface cannot consume the operator's KDBX-backed credentials on workers.
  Public configuration alone intentionally contains no credential material.
- **Temporary implementation:** Development `lab/Azure/PipelineCredentials.ps1`
  publishes an allowlist of workload runtime assets. The configuration adapter
  adds credential initialization, environment-scoped groups, delivery variables
  and export PFX mappings, and removes environment-variable dump steps.
  Published assets include configuration preparation, export and delta-report
  tasks, credential loading, runtime checks, Key Vault and DSC runtime modules.
  An existing delta-report entry point is preserved rather than replaced.
- **Validation evidence:** Read-only comparison before this repair found nine
  allowlisted runtime/template assets matching development. The existing
  delta-report workflow differed, consistent with the preservation rule. This is
  file evidence, not proof that all runtime paths were exercised.
- **Permanent owner-side change:** If this delivery mode is required, own the
  supported initializer and runtime interfaces in the workload, or adopt the
  documented versioned workload contract. Do not publish the KDBX operator database.
- **Removal condition:** The workload supplies and validates its own compatible
  credential runtime, allowing [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned runtime publication to stop.

## COMP-002 - Compile-time environment selection in legacy templates

- **Category:** Compatibility feature.
- **Reproduction:** Select a subset of configured environments in a legacy
  workflow whose stage dependencies still refer to excluded environments, or
  whose runtime matrix cannot scope credential groups at compile time.
- **Temporary implementation:** `Set-M365DscPipelineConfiguration` and
  `Set-M365DscPipelineCredentialNodes` adapt environment parameters, matrix jobs,
  environment expressions and conditional predecessor references while retaining
  the workload's stage topology.
- **Validation evidence:** Existing configuration tests exercise selected
  environments, scoped groups, preserved dependencies and repeat configuration.
  Hosted preview remains required for the selected branch.
- **Permanent owner-side change:** Expose supported environment inputs and
  compile-time credential scoping natively in workload templates.
- **Removal condition:** The owner templates satisfy that interface and pass
  all-environment and individual-environment YAML previews without adaptation.

## CONF-001 - Environment, pool and public configuration values

- **Category:** Normal deployment configuration; not an owner bug.
- **Reproduction:** Import a generic workload into a deployment with different
  environment aliases, pool or tenant names.
- **Temporary implementation:** The existing configuration flow supplies
  configured defaults and public tenant settings. Legacy and contract-aware
  workloads receive different documented public configuration projections.
- **Validation evidence:** Configuration tests cover environment/default
  preservation and public credential-free manifests.
- **Permanent owner-side change:** Retain documented parameter/configuration
  interfaces; do not hard-code this operator's tenant or pool values upstream.
- **Removal condition:** None for deployment-specific values. This configuration
  handoff is an intentional operational responsibility, not a removable fix.

## CONF-002 - Azure DevOps repository and branch bindings

- **Category:** Normal deployment configuration and orchestration safeguards.
- **Reproduction:** A manual or scripted run selects an old branch, or a pipeline
  name resolves to a definition attached to a different repository.
- **Temporary implementation:** Project configuration sets/verifies repository,
  YAML path and default branch. The runners verify repository bindings and select
  a live branch from that configured Azure DevOps repository.
- **Validation evidence:** Runner tests cover repository mismatches, numbered
  branch selection, cancellation and explicit branch requests.
- **Permanent owner-side change:** No tenant-specific default branch is required
  upstream. Maintain valid workload entry points and document branch selection.
- **Removal condition:** Repository/branch checks remain useful safeguards, even
  after workload defects are fixed.

## CONF-003 - Reapply requires an existing current DSC configuration

- **Category:** Normal deployment prerequisite; not a confirmed workload defect
  or recurrence of DEP-001.
- **Reproduction:** Reapply run **431** (`20261202.4`) reaches the Test worker's
  `Start-DscConfiguration -UseExisting` call after successful checkout and the
  new patched-module initialization step. DSC reports `Current configuration does
  not exist` and instructs the caller to use `Start-DscConfiguration -Path`
  first. Retrying `-UseExisting` cannot create that initial configuration.
- **Temporary implementation:** No code change is needed for this error.
  Push establishes the initial configuration; run Test-only reapply after that
  deployment and its validation succeed. Module initialization alone does not
  establish a current DSC configuration. Do not silently substitute push or
  download/apply a new MOF when reapply was selected.
- **Validation evidence:** The operator's screenshot shows Test's patched-module
  initialization succeeding, the missing-current-configuration error, and a
  successful Prod reapply deployment. Dev also shows a failed deployment, but
  its task error is not visible; the Test diagnosis must not be assigned to Dev
  without its log. A later-supplied screenshot of push run **430** shows Test
  deployment and validation passing. A successful Test reapply after that
  deployment is not yet established; run numbers alone do not prove completion
  order or exclude overlap.
- **Execution blocker:** Preflight access checks for an assistant-run Test-only
  push returned HTTP 401 from the Azure DevOps pipeline API. The integrated
  browser also requires sign-in. No push or reapply was queued by the assistant,
  and no worker or tenant configuration was changed by this attempt. An
  authenticated pipeline session is required to apply the operational remedy.
- **Permanent owner-side change:** No functional repair is established by this
  error. Document push-before-reapply on each target worker. An optional
  prerequisite check may improve the message while retaining reapply semantics.
- **Removal condition:** No temporary code to remove. Close the Test operational
  issue after a successful initial push and subsequent reapply on that worker.

## DEP-001 - AADGroupsSettings null handling

- **Category:** External dependency bug; relationship to the observed deployment
  exception is not fully proven by the available screenshot.
- **Reproduction:** In the pinned Microsoft365DSC implementation, omitted optional
  values can reach null-unsafe conversions; creation of a missing Group.Unified
  policy also discards its result. Push run 419 and reapply run 420 showed a
  null-method failure while AADGroupsSettings entered Set, but not the inner
  expression or a complete worker stack. Reapply run 426 shows the same resource
  entering Set and failing with a null-method error after successful checkout.
  Push run **429** now shows the same symptom in Prod after successful checkout
  and compiled-MOF download: `Test-M365DSCTargetResource` returns False, Set starts,
  and DSC reports `You cannot call a method on a null-valued expression`.
  The caller stack points to `Start-DscConfiguration` in the workload task;
  it does not identify the resource's precise failing inner expression.
- **Temporary implementation:** The development legacy runtime publisher now
  supplies the existing guarded
  `pipelines/scripts/PatchMicrosoft365DscAADGroupsSettings.ps1` and publishes
  `pipelines/scripts/LegacyDscModuleTasks.ps1` as
  `.build/LegacyDscModuleTasks.ps1` in legacy workloads. InvokeBuild hooks apply
  the patch before `InitializeModuleFolder`, then verify the installed pinned
  class file's SHA-256 hash against the patched source after copying. An
  unsupported source or a mismatched installed file stops initialization.
  The owner's `.build/DscConfigurationTasks.ps1` is not replaced.
  The legacy YAML adapter adds module initialization on the actual push and
  reapply deployment worker, using PowerShell 7 before the existing Windows
  PowerShell DSC task. Existing explicit initializers are preserved and repeat
  configuration does not duplicate them. Reapply still gets no MOF download;
  state-validation jobs and contract-aware templates are not changed.
  Both configured and development manifests currently pin Microsoft365DSC
  `2.26.1028.1`; this repair does not upgrade the dependency.
- **Validation evidence:** Existing development patch tests cover null guards,
  retaining policy creation results and idempotence. Worker-level confirmation
  of the precise failing expression is still pending. Test run 427 executes and
  reports AADGroupsSettings outside desired state, with differences in
  GroupCreationAllowedGroupName, GuestUsageGuidelinesUrl, EnableGroupCreation and
  UsageGuidelinesUrl. Its warning says the pending configuration has not
  converged. This is a genuine validation result, not a missing-script error;
  it does not prove which earlier operation caused the unconverged state.
  Run 429's displayed current values include null `GuestUsageGuidelinesUrl` and
  `UsageGuidelinesUrl`, consistent with optional-value paths guarded by the
  development workaround. This is supporting evidence, not proof of the exact
  failing expression or that publishing the workaround alone resolves the run.
  In reapply run **431**, the screenshot shows successful patched-module
  initialization on Test and a successful Prod reapply deployment. Test instead
  fails because no current DSC configuration exists (CONF-003). These results
  support progress beyond integration failures, but do not show whether Prod
  exercised the formerly failing AADGroupsSettings Set path or independently
  identify the exact source commit.
- **Integration validation:** All **66 focused local tests** pass across
  `UnifiedPipelineCredentials.Tests.ps1`, `WorkloadContract.Tests.ps1` and
  `RequiredModules.Tests.ps1`. The executable InvokeBuild tests patch a copy of
  the actual pinned class file before copying, run the installed-file check,
  repeat initialization, reject changed source and reject a mismatched installed
  file. The physical installed-module path is redirected to temporary test files
  by a mock; no real worker is changed by those tests. A local Git-origin fixture
  verifies legacy-only publication, preservation of the owner task script and
  repeat-publication idempotence. Parser and whitespace checks pass. Mocked Azure
  DevOps preview messages do not establish hosted compilation.
- **Publication evidence:** Published to the configured Azure DevOps repository
  on `ahmed/deltareport-2x` through the development legacy configuration flow:
  - Runtime patch and hook:
    `a0ef063b003cc9ed652beff9eed0f3e1c2411f80` (two new files).
  - Deployment-worker initialization:
    `829be9b1cb4e33e91bf882740e7c5ef462aad22a` (six added lines in each of
    `startDscTemplate.yml` and `startExistingDscTemplate.yml`).
  An isolated configuration worktree reproduced the two template changes and
  repeat configuration produced identical files. Azure DevOps Git API tree
  retrieval verified all four published blob identities against the committed
  repair. The owner's DSC task script, dependency manifest and export template
  were preserved, including the intervening owner export change. No upstream
  GitHub changes or pipeline runs were made.
- **Runtime validation update:** The operator's screenshot of push run **430**
  (`20261202.5`) shows successful deployment in Prod, Test and Dev, with successful
  validation in Prod and Test. Dev validation reports one different resource,
  AADAuthorizationPolicy (INV-001), rather than the earlier AADGroupsSettings
  null-method exception. This is live progress beyond the previous failure;
  the screenshot does not establish the exact source commit or whether the
  previously failing AADGroupsSettings Set branch executed. A successful
  Test reapply after its initial push remains to be verified separately.
  Do not run tenant-changing pipelines concurrently during verification.
- **Permanent owner-side change:** Microsoft365DSC maintainers should fix the
  resource; the workload owner should consume a verified fixed version, or apply
  a narrowly version-checked workaround until then. Ensure that the repaired
  pinned dependency is installed on the actual deployment worker before DSC
  starts, rather than relying solely on initialization in an earlier job.
- **Removal condition:** A fixed dependency passes missing-value, existing-policy
  and missing-policy cases and the workaround is removed from module initialization.

## DEV-001 - Parallel launcher queues dependent stateful operations together

- **Category:** Confirmed development orchestration defect; not a configured
  workload defect or a required upstream workload-owner change.
- **Reproduction:** The previous parallel launcher queued push, reapply and test
  without waiting for one another. Only deltaReport was gated on export.
  Consequently, selecting all pipelines did not respect their deployment-state
  prerequisites and permitted conflicting operations or premature validation.
  This source-level defect is confirmed independently of INV-001.
- **Temporary implementation:** The development parallel runner now waits for
  selected predecessors to succeed: `push -> reapply -> test`, plus the existing
  `export -> deltaReport` chain. Selected pairs work without requiring an
  unselected operation. Failed, canceled, queue-unconfirmed, monitoring-unavailable
  or timed-out prerequisites skip their dependents. Independent operations still
  run in parallel; standalone reapply/test do not silently trigger a push.
- **Validation evidence:** **45 focused tests pass**, covering runner branch and
  repository safeguards, dependency ordering with reversed selection order,
  standalone and pair selections, prerequisite failures, monitoring uncertainty
  and transient poll retries without duplicate queue requests. These are mocked
  execution tests, not hosted pipeline runs. All **55 management-menu tests**
  also pass (**100 targeted tests total**), along with parser and whitespace
  checks. The repair is in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper); it does not require
  republishing workload templates or changing the legacy module patch.
- **Permanent owner-side change:** None in the configured workload is needed for
  this [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned launcher repair. Retain the dependency-aware operator
  orchestration. Separate invocations, manual runs and scheduled triggers are
  outside this guard; they require operational coordination or an independently
  configured cross-run concurrency mechanism.
- **Removal condition:** No temporary workload patch to remove. A future
  orchestration replacement must preserve confirmed-success dependency gates.
- **Relationship to INV-001:** This removes a confirmed race opportunity but does
  not prove that overlap caused Dev's authorization-policy mismatch in run 430.
  The live mismatch remains unverified until an isolated deployment is observed.

## INV-001 - Dev authorization policy differs after a successful deployment task

- **Category:** Observed desired-state mismatch; root cause remains unclassified.
  This is not yet a confirmed workload defect or external dependency bug.
- **Reproduction:** Push run **430** (`20261202.5`) reports successful Dev
  deployment, then fails Dev validation on AADAuthorizationPolicy `Yes`:
  `AllowInvitesFrom` is expected to be `Everyone`, but reads
  `adminsAndGuestInviters`. Prod and Test deployment/validation are green in the
  same screenshot.
- **Temporary implementation:** No resource or desired-policy patch has been
  justified. DEV-001 repairs the confirmed parallel-launcher ordering defect,
  without assuming it caused this particular mismatch. Keep validation enabled
  and preserve the intended policy. Changing desired state merely to match the
  observed value would be a policy decision, not a demonstrated technical repair.
- **Validation evidence:** The configured workload's
  `source/1-AllTenantsConfig/AzureAd/cAADAuthorizationPolicy.yml` declares
  `AllowInvitesFrom: everyone`, consistent with the screenshot's desired value.
  The local pinned resource's Get reads the policy value and Set constructs an
  authorization-policy update for changed bound properties. This source
  inspection does not prove which update executed on Dev or its API result.
  Public environment configuration maps Dev, Test and Prod to distinct tenant
  names, so no shared-tenant-name collision was found.
  An isolated execution of the locally restored pinned AADAuthorizationPolicy
  Set method, with supplied desired/current state and a captured non-network SDK
  call, constructs `allowInvitesFrom=Everyone` for current
  `adminsAndGuestInviters`. This checks the update argument construction, not
  actual worker execution, Graph serialization, API permissions or propagation.
- **Next verification:** Inspect Dev's AADAuthorizationPolicy deployment log,
  including whether Set executed and the update result. Compare push 430 and
  reapply 431 execution timelines and source versions for overlapping writes
  to Dev; different or concurrent existing configurations are a hypothesis, not
  a confirmed cause. Check the policy again after all competing operations are
  idle to distinguish persistent drift from delayed read-back. The screenshot
  alone cannot establish update failure, propagation delay or another writer.
  A cached Azure sign-in was also checked for read-only access to the run
  timelines, but Azure DevOps resource authentication requires additional user
  interaction/MFA. No run logs or timelines were retrieved and no tenant update
  or pipeline run was issued during this investigation.
- **Permanent owner-side change:** Pending root-cause evidence. Repair the
  resource/update path if defective, or enforce appropriate orchestration if
  competing operations are established. Do not suppress the failed assertion.
- **Removal condition:** Dev validation passes with the intended authorization
  policy after the identified cause is addressed; document the verified repair
  under the appropriate owner/category before retiring any temporary code.

## DEP-002 - Transient PowerShell Gallery package download failures

- **Category:** External service availability failure with a workload resilience
  mitigation. The observed HTTP 502 is not evidence that DscConfig.M365 is
  defective or that the pinned version should change.
- **Reproduction:** The operator's screenshot of push run **443**
  (`20261203.1`) in Azure DevOps project **DSC** shows Prod failing in the
  dependency-resolution portion of `InitializeModuleFolder`. `Save-PSResource`
  receives HTTP **502 (Bad Gateway)** downloading
  `https://www.powershellgallery.com/api/v2/package/DscConfig.M365/0.8.0-preview0001`.
  Test and Dev build stages are green. This is separate from DSC resource
  execution and desired-state validation.
- **Temporary implementation:** Development's existing retry helper now accepts
  an optional fixed retry interval while retaining exponential-backoff defaults
  for existing callers. The legacy runtime publisher copies it to
  `.build/PSResourceRetry.ps1`, dot-sources it after the configured resolver's
  parameter block and replaces its two recognized direct `Save-PSResource`
  calls with `Invoke-SavePSResourceWithRetry`. These calls specify four retries
  (five total attempts) and exactly **30 seconds** between failures. Package
  names, versions, prerelease flags and destination parameters are preserved.
  The recognized old warning-only restore handler is removed: an exhausted or
  permanent failure now propagates explicitly instead of continuing.
- **Scope and safety:** Retries target actual worker downloads, not bootstrap
  URL probes or entire pipeline runs. Transient status codes include 408, 429
  and 5xx, along with recognized transient connectivity errors, including
  generic SSL/TLS connection-establishment failures. Explicit certificate
  validation failures, HTTP authentication failures, and missing-package failures
  are not retried. Certificate validation is never disabled. There are at most four waits
  (120 seconds total sleeping), excluding time spent in download attempts.
  The adapter preserves surrounding resolver behavior and line endings, is
  idempotent, and rejects unsupported call options, changed warning handlers
  or missing/ambiguous expected restore calls before writing any files.
  Workloads without a resolver receive an explicit no-adaptation message.
  Contract-aware workload files are not changed.
- **Validation evidence:** **34 focused tests passed**, covering exact
  30-second delays, five-attempt exhaustion, HTTP 401/404 without retry,
  nonterminating download errors, preserved package parameters, existing
  exponential-backoff behavior, LF/CRLF adaptation idempotence, rejection of
  unsupported owner changes, local-Git publication idempotence and the workload
  contract boundary. Sleeps and package downloads are mocked. PowerShell parser
  and whitespace checks pass; mocked preview messages are not hosted compilation.
- **Publication evidence:** Published commit
  `65cd495015c3ef7b57f93f1baa8e61805d2ee42f` to
  `https://dev.azure.com/LibreDynamics/DSC/_git/DSC`, branch
  `ahmed/deltareport-2x`, following the current development project settings.
  This is project **DSC**, not the earlier **DSC79** target. Only
  `.build/PSResourceRetry.ps1` and `Resolve-Dependency.ps1` changed. The resolver
  matches the verified development-adapter output; Azure DevOps Git API
  retrieval verified both committed blob identities and the remote branch tip
  was confirmed. Pipeline YAML, dependency pins, tenant policy and unrelated
  local [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper) configuration edits were not changed.
- **Runtime evidence:** The operator's screenshot of push run **447**
  (`20261203.2`) shows the pipeline progressing through builds, successful Prod
  deployment/validation, and successful patched-worker module initialization in
  Test. Test then fails during DSC's WinRM connection (INV-002), not package
  restore. The screenshot does not identify the executed commit or show a
  transient download followed by recovery, so it does not prove retry recovery.
  The assistant did not queue this run.
- **Live retry validation still required:** A future transient failure should
  show attempt counts and 30-second wait messages; persistent failure must still
  fail the task clearly. A successful restore without a transient failure
  verifies progress through restore, not actual retry recovery.
- **SSL follow-up (run 469, 2026-12-06):** The configured workload at revision
  `8a7dbb449c9f77ee9f529bb22f41e7cd17a77fff` failed in Prod's
  `Initialize patched worker modules` step while downloading
  `Microsoft.Graph.Applications` version `2.41.1`. The log shows attempt **1/5**
  followed immediately by `The SSL connection could not be established` and
  nested `Authentication failed`; the existing classifier did not recognize
  that transport error, so it never retried. A read-only one-byte request to
  the exact CDN package URL returned HTTP **206**, confirming package availability
  at the time of investigation. The browser screenshot's trailing quote changes
  the URL and produces HTTP **404**, a separate issue.
  The retry classifier now handles generic SSL establishment failures while
  refusing explicit certificate-chain, hostname, and expiry errors. Focused
  tests reproduce first-attempt failure without the change and cover recovery,
  five-attempt exhaustion, fixed delays, unchanged package pins, and certificate
  failures. This is a bounded resilience fix, not proof that a persistent worker
  TLS/network problem has been repaired.
  Publish the updated helper through the **devops** operation before starting a
  new run on the updated branch; rerunning a job at the old revision does not
  load the new helper. Because Test and Dev already completed their reapply
  deployment steps, select only Prod for the new reapply run rather than
  repeating the entire six-pipeline sequence.
- **Permanent owner-side change:** Own bounded transient retry handling around
  the workload's actual PSResourceGet restore calls, retaining exact package
  pins and terminal failure propagation. Prefer the upstream resolver's native
  retry support if it provides and verifies equivalent behavior.
- **Removal condition:** Supported owner resolver versions implement tested
  retry behavior and fail clearly on exhaustion; then retire this legacy
  injection and helper publication without losing download resilience.

## INV-002 - Test deployment fails WinRM authentication

- **Category:** Confirmed compiled-target/worker identity mismatch in run 449,
  following the original transport/authentication failure in run 447.
  Separate from Gallery availability and DSC resource bugs.
- **Reproduction:** Push run **447** (`20261203.2`), project **DSC**, successfully
  checks out source, downloads the MOF and initializes patched worker modules
  in Test. `Start-DscConfiguration -Path` then fails twice, including the task's
  existing delayed retry, with WinRM error `0x803380e4`. The message requires
  HTTPS or an appropriately trusted destination when Kerberos/domain
  authentication is unavailable. The displayed target is `LcmDSCTest`.
- **Initial published implementation:** Development owns
  `pipelines/scripts/Start-LocalDscConfiguration.ps1`. It requires exactly one
  configuration MOF, rejects metadata-only input, and verifies its filename
  against `[Environment]::MachineName` or `localhost` before opening any session.
  For a verified local target, it creates an explicit DCOM CIM session and
  passes that session to `Start-DscConfiguration -Path`, preserving `Wait`,
  `Force`, and error propagation. It closes the session in `finally`; cleanup
  failures produce a warning without hiding the deployment error. No artifact
  is renamed or rewritten and no WinRM/TrustedHosts setting is changed.
  A foreign/stale target is refused with actual worker, agent and environment
  information; the helper does not turn a remote deployment into a local one.
- **User-authorized two-digit aliases (development update):** The operator
  subsequently authorized tolerating the two-digit project suffix difference.
  The development helper now accepts the same `Lcm` project stem (letters and
  hyphens) and Dev/Test/Prod environment with an optional exactly two ASCII-digit
  suffix before the environment, case-insensitively. Examples include
  `LcmDSCProd` / `LcmDSC79Prod` in either direction, and
  `LcmDSC79Prod` / `LcmDSC80Prod`. The alias path also requires
  `BUILDENVIRONMENT` to match that environment and requires `-Wait`.
  This is not arbitrary substring matching: different project stems,
  cross-environment names, one/three-digit suffixes relative to the unsuffixed
  stem, FQDN extensions and missing/wrong environment selections are rejected.
  The accepted mapping is logged as a warning. A byte-identical temporary MOF
  copy is named for the actual worker and DSC receives an explicit local-worker
  DCOM session; it does not attempt to contact the alias hostname. The original
  artifact stays unchanged. Temporary files/directories are removed in `finally`
  on success or failure, with cleanup errors reported without hiding the
  deployment error.
  This update is made in the [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned helper and its tests, not as a
  configured-checkout edit. The existing legacy asset publisher will deliver it
  on a subsequent explicit runtime publication. The configured checkout remains
  at the earlier strict-identity commit
  `dfdc5ff4eaf1f259f78cc8fdd4da2a8b8aded2bb`; no new push or pipeline run was
  performed for this development-only change.
- **Alias update validation:** **57 focused tests passed**, including 18 new
  alias cases covering both mapping directions, different two-digit values,
  Dev/Test/Prod and case-insensitive environment matching, rejected near-matches,
  byte-preserving local-name staging, synchronous execution and cleanup on
  deployment/session failures. Cleanup warnings preserve the primary error.
  Existing exact-match/localhost behavior, task adaptation, publisher
  idempotence and contract boundaries still pass. Platform identity and the
  temporary root are substituted only in test copies; production exposes no
  machine-identity override. Windows PowerShell 5.1 parser and whitespace checks
  pass. The configured checkout's unchanged commit and clean state were verified.
  No live deployment is claimed.
- **Development integration:** The development task uses the helper for its two
  push attempts. `lab/Azure/PipelineCredentials.ps1` publishes the helper and
  narrowly replaces only the two recognized push calls in the legacy owner's
  `.build/DscConfigurationTasks.ps1`. It preserves owner imports, initialization,
  retry timing, reapply and validation. Adaptation is idempotent and preserves
  line endings and UTF-8 BOM; custom transport/call shapes or ambiguous tasks
  stop before publication writes. Contract-aware workloads are not modified.
- **Pre-repair source evidence:** The configured DSC task called
  `Start-DscConfiguration -Path` without an explicit CIM session or credentials.
  The compiled MOF filename determines the target in this mode. Workload node
  names incorporate the configured project name. Deployment agent selection
  uses `buildEnvironment` demands, not a specific computer-name match. These
  mechanisms permit a target/worker mismatch but do not establish that one
  occurred. Prod deployment and validation are green in the screenshot.
- **Subsequent runtime evidence:** The operator's screenshot of push run **449**
  (`20261203.3`) shows the published local helper executing in the Prod
  deployment. It refuses MOF target `LcmDSCProd` because the actual worker and
  `Agent.MachineName` are `LcmDSC79Prod`. The existing outer task retries after
  24 seconds, then reports the same identity error. No configuration was applied
  by either guarded attempt. This proves an identity mismatch and execution of
  the safeguard, not successful DCOM deployment or the exact run source SHA.
  The screenshot includes Prod, Test and Dev stages, rather than a Test-only
  selection.
- **Naming trace:** Both development and configured public settings currently
  specify `ProjectName: DSC` and `AgentPoolName: DSC`. The configured
  `source/BuildAgents/Prod/LcmProd.yml` derives its node name from that project
  name, producing `LcmDSCProd`. Development VM naming likewise uses
  `Lcm<ProjectName><Environment>`. The deployment template demands only the
  matching `buildEnvironment`, not a machine-name match. Therefore those
  demands do not exclude an environment-matching `DSC79` worker from this job.
  The screenshot does not establish whether the old worker was intentionally
  reused, whether correctly named workers exist, or why that registration is
  in the selected pool.
- **Original transport validation:** **110 focused and dependent regression tests passed**,
  including 13 new
  transport/adapter cases. Coverage includes machine-name and localhost targets,
  explicit DCOM/session selection, unchanged artifacts, remote/missing/multiple/
  metadata-only rejection, deployment/session failures, session cleanup,
  LF/CRLF and adapter idempotence, custom transport rejection, local-Git
  publication idempotence, contract boundaries and existing pinned-module hooks.
  Shared-pipeline and workload-runtime regression suites also passed; their
  preview API responses are mocked, not hosted YAML compilation evidence.
  CIM and deployment calls are mocked; no local LCM or tenant was changed.
  Windows PowerShell 5.1 accepts the helper syntax and exposes the required
  `Start-DscConfiguration -Path -CimSession` parameter set and DCOM session
  options. PowerShell parser and whitespace checks pass.
- **Publication evidence:** Published commit
  `dfdc5ff4eaf1f259f78cc8fdd4da2a8b8aded2bb` to
  `https://dev.azure.com/LibreDynamics/DSC/_git/DSC`, branch
  `ahmed/deltareport-2x`. Only `.build/DscConfigurationTasks.ps1` and
  `pipelines/scripts/Start-LocalDscConfiguration.ps1` changed. The development
  publisher performed the commit/push; unrelated runtime assets were checked
  for equality beforehand and the existing owner delta-report entrypoint was
  preserved. Azure DevOps Git API verified both hosted blob identities, and
  the remote branch tip and clean configured checkout were confirmed.
  Upstream GitHub, pipeline YAML, tenant policy and project configuration were
  not changed by this repair.
- **Operational guidance before the alias update:** Inspect the configured Azure
  DevOps pool `DSC` and its agent machine names/capabilities. Under the current
  naming model, the expected machines are `LcmDSCDev`, `LcmDSCTest` and
  `LcmDSCProd`. Ensure the intended environment jobs can select the corresponding
  correctly named worker, rather than the old `DSC79` machines. If these workers
  do not exist, bootstrap's worker VM creation and agent setup
  operations provision/register workers for the current project; these are
  infrastructure-changing operations and were not run automatically.
  Do not disable shared workers indiscriminately, change `ProjectName` back
  merely to alter MOF names, rename a MOF, or bypass the identity guard.
  Intentional reuse of the `DSC79` workers requires a deliberate target mapping
  and verification of their environment/tenant binding before changing source.
- **Updated retry guidance:** Once the development alias helper is explicitly
  published, the authorized two-digit naming difference no longer requires
  renaming or recreating a worker. Verify the selected worker's environment/
  tenant binding, select Test only, and queue a new push run containing that
  publication. All other identity mismatches still require correction.
- **Live verification still required:** The assistant queued neither run.
  Correct the worker/target alignment or publish the authorized alias helper
  first, then run an isolated
  Test push from the published branch. A same-worker MOF should log its verified
  identity and explicit DCOM transport, then pass deployment and validation.
  If the new diagnostic reports a mismatch outside the allowed two-digit alias,
  correct stale node naming or Test agent capabilities and rebuild the MOF;
  do not bypass the guard.
  Intentionally remote targets need owner-managed authenticated transport.
  Neither the screenshot nor mocked tests establish that DCOM works on the
  actual worker or that the original failure is resolved end-to-end.
- **Permanent owner-side change:** Make the deployment target and supported
  transport explicit, with identity checks rather than implicit workgroup
  hostname authentication. Own an equivalent tested local transport helper
  when the compiled node is the deployment worker.
- **Run 456 transport correction:** Authenticated inspection of push run **456**
  (`20261205.1`) confirms that `LcmDSCTest` is both the MOF target and worker.
  Both addressed DCOM attempts fail during the CIM invocation with
  `Literal string declaration is not complete`, showing buffer `"0^`.
  The Test artifact is UTF-8 without BOM, contains no NUL bytes, and declares
  the pinned `xPSDesiredStateConfiguration` **9.2.1** and Microsoft365DSC
  **2.26.1028.1** versions. This does not establish an encoding defect.
  A harmless local Windows PowerShell 5.1 `Test-DscConfiguration
  -ReferenceConfiguration` probe reproduces native syntax failures with
  an explicitly addressed DCOM session for both UTF-8 and UTF-16 LE BOM.
  The same UTF-8 registry reference MOF completes its read-only test using
  `New-CimSession` without `-ComputerName` or transport options. Although that
  session reports protocol DCOM and computer name `localhost`, it uses the
  working hostname-free local route, not the addressed DCOM route.
  The [Orchestrator/Bootstrapper](Glossary.md#orchestrator-bootstrapper)-owned
  helper now uses that route. After the existing identity checks, machine-named
  and authorized alias artifacts require `-Wait` and are copied byte-for-byte
  to a temporary `localhost.mof`, matching the local session. Existing
  `localhost.mof` artifacts need no copy. No encoding conversion, WinRM trust
  change, identity override, or retry change is introduced.
  The existing legacy runtime publisher delivers the updated helper on the
  next explicit publication; this correction was not pushed or queued.
  Direct worker diagnostics were denied the Azure VM run-command permission,
  so live run success is not claimed. The local probe only tested an existing
  registry value; it applied no DSC configuration. Republish the helper and
  rerun an isolated Test deployment and validation before treating run 456 as
  resolved end-to-end. Earlier DCOM implementation and validation notes above
  describe the superseded addressed transport.
  **Validation:** All **63** focused deployment and legacy publisher regression
  tests pass, including UTF-8/UTF-16 byte preservation, localhost staging,
  synchronous staging, identity/alias rejection, cleanup and publication
  boundaries. A Windows PowerShell 5.1 probe also exercises the changed helper
  with real local CIM, intercepting only the final deployment call with the
  read-only registry reference test. The native reference returns **0**,
  original/staged hashes match, and the temporary directory is removed.
- **Removal condition:** The owner implements equivalent target/transport
  safeguards, and a new isolated Test deployment and validation pass. Then
  retire the compatibility call-site adaptation and helper publication.

## Further dependency findings

See [the upstream change register](upstream-changes.md) for DSC engine, composite,
metadata and compilation findings. Investigation entries are not confirmed
defects, and development-only workarounds must not be reported as already applied
to the configured workload without separate evidence.