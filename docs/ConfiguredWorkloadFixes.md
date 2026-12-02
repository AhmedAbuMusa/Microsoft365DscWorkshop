# Configured workload owner handoff

## Scope and evidence

This report distinguishes workload defects from optional compatibility support,
normal deployment configuration, and external dependency bugs. A development-only
workaround is not evidence that the configured workload has received it.
Development-owned orchestration findings are recorded separately and are not
configured-workload owner repair requests.

The configured workload is a legacy flat-layout repository imported from
`AhmedMahmoudMS/Microsoft365DscWorkshop`. Temporary adaptations are owned by the
development checkout and published to the configured Azure DevOps branch; the
GitHub upstream is not modified. Workload templates declaring contract v1 remain
workload-owned and are not rewritten by the legacy adapter.

WL-001 was published on 2026-12-02 and its hosted source was verified. Subsequent
operator screenshots confirm successful source checkout and build-script startup
in the affected deployment jobs. Direct build API inspection remains unavailable;
the screenshots do not establish the executed commit SHA.
Local tests, hosted YAML compilation, source checkout, and DSC validation are
separate evidence levels; none should be substituted for another.

## WL-001 delivery and runtime verification

- **Published branch:** `ahmed/deltareport-2x` in the configured Azure DevOps
  workload repository.
- **Published commit:** `86645c517983e97314d2ed1e77bfe22fc36702b4`.
- **Configuration flow:** The existing development configuration helper generated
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

## WL-001 - Missing source checkout in deployment jobs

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
- **Permanent owner-side change:** Add an explicit source checkout before local
  script tasks in the affected deployment jobs. Preserve any intentional custom
  checkout path and make task paths agree with it.
- **Removal condition:** Owner source contains the checkout, the imported branch
  retains it, and an isolated test run verifies source checkout and task startup
  on a clean agent workspace. The adapter can then be removed after supported
  legacy versions no longer need it; until then it must remain idempotent.

## WL-002 - Push deployment does not download compiled MOF artifacts

- **Category:** Confirmed workload defect, separate from WL-001 and DEP-001.
- **Reproduction:** Push run 425 successfully built environments and checked out
  deployment source, then `StartDscConfiguration` failed because the expected
  `output\MOF\<environment>` directory did not exist in that deployment workspace.
  The workload build template publishes `MOF_<environment>` from its MOF output
  root. The push deployment template has `download: None` and no explicit MOF
  download. Source checkout does not transfer generated output from a build job.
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
  reproduced the template through the existing development configuration helper,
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
  documented versioned workload contract. Do not publish an operator database.
- **Removal condition:** The workload supplies and validates its own compatible
  credential runtime, allowing development-owned runtime publication to stop.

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
  checks. The repair is in the development checkout; it does not require
  republishing workload templates or changing the legacy module patch.
- **Permanent owner-side change:** None in the configured workload is needed for
  this development-owned launcher repair. Retain the dependency-aware operator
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

## Further dependency findings

See [the upstream change register](upstream-changes.md) for DSC engine, composite,
metadata and compilation findings. Investigation entries are not confirmed
defects, and development-only workarounds must not be reported as already applied
to the configured workload without separate evidence.