import SyrusModel.LegalJobWorkflowPairs
import SyrusModel.AutoApproval
import SyrusModel.BranchCleanup
import SyrusModel.BranchTruthPublication
import SyrusModel.BuildEgress
import SyrusModel.ChatTurns
import SyrusModel.TurnFlag
import SyrusModel.ChatProviderPin
import SyrusModel.TrainEvidence
import SyrusModel.TrainOrder
import SyrusModel.MergeExclusion
import SyrusModel.LandingGradeRetirement
import SyrusModel.EpicTurn
import SyrusModel.EpicTransitions
import SyrusModel.QueueExecution
import SyrusModel.ReviewBarrier
import SyrusModel.ReadySet
import SyrusModel.PluginDeletion
import SyrusModel.PluginRemoval
import SyrusModel.PlatformIdentityLinking
import SyrusModel.PreviewBrokerSafety
import SyrusModel.SignerPrefix
import SyrusModel.SourceTransfer
import SyrusModel.SourceFingerprint
import SyrusModel.RuntimeResultFence
import SyrusModel.ExecutionOwnership
import SyrusModel.LocalModeConfirmation
import SyrusModel.GraderFailureAcceptance
import SyrusModel.GraderCollectEvidence
import SyrusModel.ProviderRoutingHolds
import SyrusModel.OutcomeOverrideOnce
import SyrusModel.RepairVocabulary
import SyrusModel.GithubStandingApprovals
import SyrusModel.ForcePushLease
import SyrusModel.GitFailureClassification
import SyrusModel.RecoveryEffectSafety
import SyrusModel.RecoveryRetryability
import SyrusModel.BreakGlass
import SyrusModel.RepositoryRoles
import SyrusModel.RepositoryAccess
import SyrusModel.RunQueueRouting
import SyrusModel.WorkspaceCheckoutSource
import SyrusModel.EmergencyLand
import SyrusModel.LandingLaneRecipients
import SyrusModel.PendingActionMoot
import SyrusModel.PushProtectionRecovery
import SyrusModel.PushOwnership
import SyrusModel.RoleEscalation
import SyrusModel.RetryOffer
import SyrusModel.RelaySessionBinding
import SyrusModel.DeploySecretRedaction
import SyrusModel.Oracle.Protocol

/-!
# The core pure decisions as oracle models (formal/ORACLE.md, step 2)

Each model's answer is the model's own definition on decoded input, and its
`cases` are every small input, so `syrus_oracle fixture <name>` writes the
committed `formal/fixtures/<name>.json` that a spec under `spec/formal/`
compares with the Ruby. Input and output field names are the Ruby-facing
names the specs read; the codecs below map them to the model's types.
-/

namespace SyrusModel
namespace Oracle

open Lean

structure RelaySessionBindingInput where
  numeric_ref : Bool
  runtime_exists : Bool
  runtime_owned : Bool
  worker_call_exists : Bool
  worker : String
  session : String
  deriving ToJson, FromJson

structure RelaySessionBindingOutput where
  media_accepted : Bool
  bytes_accepted : Bool
  media_name : String
  byte_scope : String
  deriving ToJson, FromJson

def relaySessionBinding : Model :=
  let facts := [false, true].flatMap fun numericRef =>
    [false, true].flatMap fun runtimeExists =>
      [false, true].flatMap fun runtimeOwned =>
        [false, true].map fun workerCallExists =>
          (numericRef, runtimeExists, runtimeOwned, workerCallExists)
  let workers := ["worker-a", "worker.b"]
  Model.ofFn "relay_session_binding" .fixture
    (fun (i : RelaySessionBindingInput) =>
      let ownership : RelaySessionBinding.OwnershipInput :=
        ⟨i.numeric_ref, i.runtime_exists, i.runtime_owned, i.worker_call_exists⟩
      (⟨RelaySessionBinding.acceptsMedia ownership,
        RelaySessionBinding.acceptsBytes ownership,
        RelaySessionBinding.mediaName i.worker i.session,
        RelaySessionBinding.byteScope i.worker i.session⟩ : RelaySessionBindingOutput))
    (facts.flatMap fun (numericRef, runtimeExists, runtimeOwned, workerCallExists) =>
      workers.map fun worker =>
        ⟨numericRef, runtimeExists, runtimeOwned, workerCallExists, worker,
          if numericRef then "17" else "opaque-session"⟩)
def chatProviderPinProviderTable : List (ChatProviderPin.Provider × String) :=
  [(.claude, "claude"), (.codex, "codex"), (.nonChat, "non_chat")]
instance : ToJson ChatProviderPin.Provider := ⟨enumToJson chatProviderPinProviderTable⟩
instance : FromJson ChatProviderPin.Provider :=
  ⟨enumFromJson "chat provider" chatProviderPinProviderTable⟩

def chatProviderPinSourceTable : List (ChatProviderPin.Source × String) :=
  [(.explicit, "explicit"), (.routingRule, "routing_rule"), (.default, "default")]
instance : ToJson ChatProviderPin.Source := ⟨enumToJson chatProviderPinSourceTable⟩
instance : FromJson ChatProviderPin.Source :=
  ⟨enumFromJson "chat provider source" chatProviderPinSourceTable⟩

structure ChatProviderPinInput where
  explicit_provider : Option ChatProviderPin.Provider
  valid_context : Bool
  matching_rule : Bool
  hold : Bool
  panel : Bool
  candidate : ChatProviderPin.Provider
  candidate_available : Bool
  account_allowed : Bool
  routing_error : Bool
  default_provider : ChatProviderPin.Provider
  deriving ToJson, FromJson

structure ChatProviderPinOutput where
  provider : ChatProviderPin.Provider
  source : ChatProviderPin.Source
  deriving ToJson, FromJson

/-- Representative inputs covering every exit of the routing decision. -/
def chatProviderPin : Model :=
  Model.ofFn "chat_provider_pin" .fixture
    (fun (i : ChatProviderPinInput) =>
      let selected := ChatProviderPin.select {
        explicit := i.explicit_provider, validContext := i.valid_context,
        matchingRule := i.matching_rule, hold := i.hold, panel := i.panel,
        candidate := i.candidate, candidateAvailable := i.candidate_available,
        accountAllowed := i.account_allowed, routingError := i.routing_error,
        defaultProvider := i.default_provider }
      ({ provider := selected.provider, source := selected.source } : ChatProviderPinOutput))
    [ ⟨some .claude, false, false, true, true, .nonChat, false, false, true, .codex⟩,
      ⟨some .codex, true, true, false, false, .claude, true, true, false, .claude⟩,
      ⟨none, false, true, false, false, .claude, true, true, false, .codex⟩,
      ⟨none, true, false, false, false, .claude, true, true, false, .codex⟩,
      ⟨none, true, true, true, false, .claude, true, true, false, .codex⟩,
      ⟨none, true, true, false, true, .claude, true, true, false, .codex⟩,
      ⟨none, true, true, false, false, .claude, false, true, false, .codex⟩,
      ⟨none, true, true, false, false, .claude, true, false, false, .codex⟩,
      ⟨none, true, true, false, false, .nonChat, true, true, false, .codex⟩,
      ⟨none, true, true, false, false, .claude, true, true, true, .codex⟩,
      ⟨none, true, true, false, false, .claude, true, true, false, .codex⟩,
      ⟨none, true, true, false, false, .codex, true, true, false, .claude⟩ ]

structure RepairWorkspaceInput where
  blocked : Bool
  local_tree : Bool
  snapshot_complete : Bool
  durable_available : Bool
  durable_matches : Bool
  deriving ToJson, FromJson

structure RepairWorkspaceOutput where
  mode : String
  deriving ToJson, FromJson

def repairWorkspace : Model :=
  Model.ofFn "repair_workspace" .fixture
    (fun (i : RepairWorkspaceInput) =>
      let mode := match WorkspaceCheckoutSource.repair i.blocked i.local_tree i.snapshot_complete
          i.durable_available i.durable_matches with
        | .snapshot => "snapshot"
        | .retryFromSource => "retry_from_source"
        | .unavailable => "unavailable"
      (⟨mode⟩ : RepairWorkspaceOutput))
    ([false, true].flatMap fun blocked =>
      [false, true].flatMap fun localTree =>
        [false, true].flatMap fun complete =>
          [false, true].flatMap fun available =>
            [false, true].map fun matchesSha => ⟨blocked, localTree, complete, available, matchesSha⟩)

def workspaceRequirementTable : List (WorkspaceCheckoutSource.Requirement × String) :=
  [(.fresh, "fresh"), (.followUp, "follow_up"), (.checkpoint, "checkpoint"),
   (.recovery, "recovery"),
   (.integration, "integration")]
instance : ToJson WorkspaceCheckoutSource.Requirement := ⟨enumToJson workspaceRequirementTable⟩
instance : FromJson WorkspaceCheckoutSource.Requirement :=
  ⟨enumFromJson "workspace requirement" workspaceRequirementTable⟩

def workspaceSourceTable : List (WorkspaceCheckoutSource.Source × String) :=
  [(.priorWorkspace, "prior_workspace"), (.requiredBranch, "required_branch"),
   (.checkpoint, "checkpoint"), (.publishedBranch, "published_branch"),
   (.durableProgress, "durable_progress"), (.base, "base"), (.unavailable, "unavailable")]
instance : ToJson WorkspaceCheckoutSource.Source := ⟨enumToJson workspaceSourceTable⟩
instance : FromJson WorkspaceCheckoutSource.Source :=
  ⟨enumFromJson "workspace source" workspaceSourceTable⟩

structure WorkspaceCheckoutSourceInput where
  requirement : WorkspaceCheckoutSource.Requirement
  workspace_present : Bool
  workspace_matches : Bool
  required_declared : Bool
  required_available : Bool
  checkpoint_present : Bool
  checkpoint_matches : Bool
  published_required : Bool
  published_available : Bool
  prior_mutation : Bool
  durable_available : Bool
  durable_matches : Bool
  deriving ToJson, FromJson

structure WorkspaceCheckoutSourceOutput where
  source : WorkspaceCheckoutSource.Source
  deriving ToJson, FromJson

def workspaceCheckoutSource : Model :=
  Model.ofFn "workspace_checkout_source" .fixture
    (fun (i : WorkspaceCheckoutSourceInput) =>
      ({ source := WorkspaceCheckoutSource.select i.workspace_present i.required_declared
          i.required_available i.checkpoint_present i.published_required i.published_available
          i.prior_mutation i.durable_available } : WorkspaceCheckoutSourceOutput))
    [ ⟨.fresh, true, true, false, false, false, true, false, false, false, false, true⟩,
      ⟨.fresh, false, true, false, false, false, true, false, false, false, false, true⟩,
      ⟨.followUp, false, true, false, false, false, true, true, true, false, false, true⟩,
      ⟨.followUp, false, true, false, false, false, true, true, false, false, false, true⟩,
      ⟨.checkpoint, false, true, false, false, true, true, false, false, true, true, true⟩,
      ⟨.integration, false, true, true, true, false, true, true, true, false, false, true⟩,
      ⟨.integration, false, true, true, true, true, true, true, true, false, false, true⟩,
      ⟨.integration, false, true, true, false, true, true, true, true, false, false, true⟩,
      ⟨.integration, false, true, true, false, false, true, true, true, false, false, true⟩,
      ⟨.recovery, false, true, false, false, false, true, false, false, true, true, true⟩,
      ⟨.recovery, false, true, false, false, false, true, false, false, true, false, true⟩ ]
/-! ## `build_egress`: build-network policy and resolver -/

def buildEgressSourceTable : List (BuildEgress.SourceClass × String) :=
  [(.publicSource, "os_mirror"), (.publicSource, "language_registry"),
   (.ordinary, "exact_domain"), (.repositoryNamespace, "repository_namespace"),
   (.internalMirror, "internal_mirror")]

def buildEgressPathTable : List (BuildEgress.Path × String) :=
  [(.absent, "absent"), (.safePrefix, "safe_prefix"),
   (.safeOther, "safe_other"), (.unsafePath, "unsafe")]

inductive BuildEgressMirror
  | none | same | other | all | optional
  deriving DecidableEq, BEq, Repr

def buildEgressMirrorTable : List (BuildEgressMirror × String) :=
  [(.none, "none"), (.same, "same"), (.other, "other"),
   (.all, "all"), (.optional, "optional")]

instance : ToJson BuildEgressMirror := ⟨enumToJson buildEgressMirrorTable⟩
instance : FromJson BuildEgressMirror :=
  ⟨enumFromJson "required mirror" buildEgressMirrorTable⟩

inductive BuildEgressAddresses
  | emptySet | publicSet | privateSet | neverSet | mixedSet
  deriving DecidableEq, BEq, Repr

def buildEgressAddressesTable : List (BuildEgressAddresses × String) :=
  [(.emptySet, "empty"), (.publicSet, "public"), (.privateSet, "private"),
   (.neverSet, "never"), (.mixedSet, "mixed")]

instance : ToJson BuildEgressAddresses := ⟨enumToJson buildEgressAddressesTable⟩
instance : FromJson BuildEgressAddresses :=
  ⟨enumFromJson "address set" buildEgressAddressesTable⟩

structure BuildEgressInput where
  source_class : String
  host_matches : Bool
  port_matches : Bool
  path : String
  mirror : BuildEgressMirror
  addresses : BuildEgressAddresses
  allow_private : Bool
  deriving ToJson, FromJson

structure BuildEgressOutput where
  decision : String
  resolves : Bool
  deriving ToJson, FromJson

def buildEgressSource (name : String) : BuildEgress.SourceClass :=
  (buildEgressSourceTable.find? (·.2 == name)).map (·.1) |>.getD .ordinary

def buildEgressPath (name : String) : BuildEgress.Path :=
  (buildEgressPathTable.find? (·.2 == name)).map (·.1) |>.getD .unsafePath

def buildEgressAddressList : BuildEgressAddresses → List BuildEgress.AddressClass
  | .emptySet => []
  | .publicSet => [.publicAddress]
  | .privateSet => [.privateAddress]
  | .neverSet => [.neverAddress]
  | .mixedSet => [.publicAddress, .neverAddress]

def buildEgressRules (i : BuildEgressInput) : List BuildEgress.Rule :=
  let source : BuildEgress.Rule :=
    { source := buildEgressSource i.source_class, host := 1,
      port := 443, ecosystem := some 1 }
  let mirror : BuildEgress.Rule :=
    { source := .internalMirror, host := 2, port := 443,
      ecosystem := if i.mirror == .all then none else if i.mirror == .other then some 2 else some 1,
      required := i.mirror != .optional }
  if i.mirror == .none then [source] else [source, mirror]

def buildEgress : Model :=
  Model.ofFn "build_egress" .fixture
    (fun (i : BuildEgressInput) =>
      let request : BuildEgress.Request :=
        { host := if i.host_matches then 1 else 3,
          port := if i.port_matches then 443 else 80,
          path := buildEgressPath i.path }
      let decision := BuildEgress.policyDecision (buildEgressRules i) request
      ({ decision := match decision with
          | .allowed => "allowed" | .mirrorRequired => "mirror_required" | .denied => "denied",
         resolves := BuildEgress.resolves (buildEgressAddressList i.addresses) i.allow_private }
        : BuildEgressOutput))
    (buildEgressSourceTable.flatMap fun (_, source) =>
      [true, false].flatMap fun host => [true, false].flatMap fun port =>
      buildEgressPathTable.flatMap fun (_, path) =>
      (buildEgressMirrorTable.zip buildEgressAddressesTable).flatMap fun ((mirror, _), (addresses, _)) =>
      [true, false].map fun allow => ⟨source, host, port, path, mirror, addresses, allow⟩)

def graderBaseEvidenceTable : List (GraderFailureAcceptance.BaseEvidence × String) :=
  [(.none, "none"), (.fullCommandFailed, "full_command_failed"),
   (.perTestSame, "per_test_same"), (.perTestDifferent, "per_test_different")]
instance : ToJson GraderFailureAcceptance.BaseEvidence := ⟨enumToJson graderBaseEvidenceTable⟩
instance : FromJson GraderFailureAcceptance.BaseEvidence :=
  ⟨enumFromJson "base evidence" graderBaseEvidenceTable⟩

structure GraderFailureAcceptanceInput where
  base_evidence : GraderFailureAcceptance.BaseEvidence
  same_commit_flip : Bool
  deriving ToJson, FromJson

structure GraderFailureAcceptanceOutput where
  base_inherited : Bool
  flaky_dismissed : Bool
  accepted : Bool
  deriving ToJson, FromJson

def graderFailureAcceptance : Model :=
  Model.ofFn "grader_failure_acceptance" .fixture
    (fun (i : GraderFailureAcceptanceInput) =>
      ({ base_inherited := GraderFailureAcceptance.inherited i.base_evidence,
         flaky_dismissed := GraderFailureAcceptance.knownFlaky i.same_commit_flip,
         accepted := GraderFailureAcceptance.accepted i.base_evidence i.same_commit_flip }
        : GraderFailureAcceptanceOutput))
    (graderBaseEvidenceTable.flatMap fun (base, _) =>
      [false, true].map fun flip => ⟨base, flip⟩)

def branchTruthRelationTable : List (BranchTruthPublication.Relation × String) :=
  [(.absent, "absent"), (.identical, "identical"), (.fastForward, "fast_forward"),
   (.rewrite, "rewrite"), (.remoteAhead, "remote_ahead"), (.equivalent, "equivalent"),
   (.remoteContainsLocal, "remote_contains_local"), (.localContainsRemote, "local_contains_remote"),
   (.diverged, "diverged"), (.unknown, "unknown")]
instance branchTruthRelationToJson : ToJson BranchTruthPublication.Relation := ⟨enumToJson branchTruthRelationTable⟩
instance branchTruthRelationFromJson : FromJson BranchTruthPublication.Relation := ⟨enumFromJson "branch relation" branchTruthRelationTable⟩

def freshnessTable : List (BranchTruthPublication.Freshness × String) :=
  [(.unknown, "unknown"), (.stale, "stale"), (.fresh, "fresh")]
instance branchTruthFreshnessToJson : ToJson BranchTruthPublication.Freshness := ⟨enumToJson freshnessTable⟩
instance branchTruthFreshnessFromJson : FromJson BranchTruthPublication.Freshness := ⟨enumFromJson "freshness" freshnessTable⟩

def branchTruthOutcomeTable : List (BranchTruthPublication.Outcome × String) :=
  [(.publish, "publish"), (.upToDate, "up_to_date"), (.adoptRemote, "adopt_remote"),
   (.rebaseOntoRemote, "rebase_onto_remote"), (.ambiguous, "ambiguous")]
instance branchTruthOutcomeToJson : ToJson BranchTruthPublication.Outcome := ⟨enumToJson branchTruthOutcomeTable⟩
instance branchTruthOutcomeFromJson : FromJson BranchTruthPublication.Outcome := ⟨enumFromJson "branch outcome" branchTruthOutcomeTable⟩

def pushFormTable : List (BranchTruthPublication.PushForm × String) :=
  [(.direct, "direct"), (.configured, "configured")]
instance branchTruthPushFormToJson : ToJson BranchTruthPublication.PushForm := ⟨enumToJson pushFormTable⟩
instance branchTruthPushFormFromJson : FromJson BranchTruthPublication.PushForm := ⟨enumFromJson "push form" pushFormTable⟩

structure BranchTruthPublicationInput where
  relation : BranchTruthPublication.Relation
  local_freshness : BranchTruthPublication.Freshness
  remote_freshness : BranchTruthPublication.Freshness
  push_form : BranchTruthPublication.PushForm
  deriving ToJson, FromJson

structure BranchTruthPublicationOutput where
  outcome : BranchTruthPublication.Outcome
  recorded : Bool
  deriving ToJson, FromJson

def branchTruthPublication : Model :=
  Model.ofFn "branch_truth_publication" .fixture
    (fun (i : BranchTruthPublicationInput) =>
      ({ outcome := BranchTruthPublication.outcomeFor i.relation i.local_freshness i.remote_freshness,
         recorded := BranchTruthPublication.recordsPush i.push_form } : BranchTruthPublicationOutput))
    (branchTruthRelationTable.flatMap fun (relation, _) =>
      freshnessTable.flatMap fun (localFresh, _) => freshnessTable.flatMap fun (remoteFresh, _) =>
         pushFormTable.map fun (form, _) => ⟨relation, localFresh, remoteFresh, form⟩)
/-! ## `branch_cleanup`: `BranchCleanup::Reconciler#unsafe_reason` -/

structure BranchCleanupInput where
  external_job : Bool
  syrus_namespace : Bool
  default_branch : Bool
  live_job : Bool
  active_workflow : Bool
  active_train : Bool
  required_by_open_work : Bool
  open_pull_request : Bool
  coding_action : String
  coding_checkout : Option String
  job_remote : Bool
  scratch_remote : Bool
  lifecycle_path : Option String
  job_closed : Bool
  correct_repository : Bool
  pr_closed : Bool
  no_live_stacked_child : Bool
  train_terminal : Bool
  landing_recorded : Bool
  deriving ToJson, FromJson

structure BranchCleanupOutput where
  may_delete : Bool
  next_checkout : Option String
  next_job_remote : Bool
  next_scratch_remote : Bool
  lifecycle_may_delete : Bool
  deriving ToJson, FromJson

def codingBranchOf? : Option String → Option BranchCleanup.CodingBranch
  | some "job" => some .job
  | some "scratch" => some .scratch
  | _ => none

def codingBranchName : Option BranchCleanup.CodingBranch → Option String
  | some .job => some "job"
  | some .scratch => some "scratch"
  | none => none

def codingActionOf : String → BranchCleanup.CodingAction
  | "takeover" => .takeover
  | "push" => .push
  | "cancel_workspace" | "cancel_takeover" => .cancel
  | _ => .stutter

def lifecyclePathOf? : Option String → Option BranchCleanup.LifecyclePath
  | some "grace_expiry" => some .graceExpiry
  | some "fork_pr_closed" => some .forkPrClosed
  | some "reset" => some .reset
  | some "auto_merge" => some .autoMerge
  | some "train_landed" => some .trainLanded
  | some "train_failed" => some .trainFailed
  | some "train_member_landed" => some .trainMemberLanded
  | _ => none

def branchCleanup : Model :=
  let bools := [true, false]
  Model.ofFn "branch_cleanup" .fixture
    (fun (i : BranchCleanupInput) =>
      let facts : BranchCleanup.Facts :=
        { externalJob := i.external_job, syrusNamespace := i.syrus_namespace,
          defaultBranch := i.default_branch, liveJob := i.live_job,
          activeWorkflow := i.active_workflow, activeTrain := i.active_train,
          requiredByOpenWork := i.required_by_open_work,
          openPullRequest := i.open_pull_request }
      let state : BranchCleanup.CodingState :=
        { checkout := codingBranchOf? i.coding_checkout, jobRemote := i.job_remote,
          scratchRemote := i.scratch_remote }
      let next := BranchCleanup.codingStep state (codingActionOf i.coding_action)
      let guard : BranchCleanup.LifecycleGuard :=
        { jobClosed := i.job_closed, correctRepository := i.correct_repository,
          prClosed := i.pr_closed, noLiveStackedChild := i.no_live_stacked_child,
          trainTerminal := i.train_terminal, landingRecorded := i.landing_recorded }
      let lifecycle := (lifecyclePathOf? i.lifecycle_path).any fun path =>
        BranchCleanup.lifecycleMayDelete path guard
      ({ may_delete := BranchCleanup.mayDelete facts,
         next_checkout := codingBranchName next.checkout,
         next_job_remote := next.jobRemote,
         next_scratch_remote := next.scratchRemote,
         lifecycle_may_delete := lifecycle } : BranchCleanupOutput))
    ((bools.flatMap fun e => bools.flatMap fun n => bools.flatMap fun d =>
      bools.flatMap fun j => bools.flatMap fun w => bools.flatMap fun t =>
      bools.flatMap fun r => bools.map fun p =>
        ⟨e, n, d, j, w, t, r, p, "decision", none, true, false,
          none, false, false, false, false, false, false⟩) ++
      ([none, some "job", some "scratch"].flatMap fun checkout =>
        bools.flatMap fun jobRemote => bools.flatMap fun scratchRemote =>
          ["takeover", "push", "cancel_workspace", "cancel_takeover"].map fun action =>
            ⟨false, true, false, action != "cancel_workspace" && action != "cancel_takeover",
              false, false, false, false, action, checkout, jobRemote, scratchRemote,
              none, false, false, false, false, false, false⟩) ++
      (["grace_expiry", "fork_pr_closed", "reset", "auto_merge", "train_landed",
        "train_failed", "train_member_landed"].flatMap fun path =>
          bools.flatMap fun jobClosed => bools.flatMap fun correctRepository =>
          bools.flatMap fun prClosed => bools.flatMap fun noLiveStackedChild =>
          bools.flatMap fun trainTerminal => bools.map fun landingRecorded =>
            ⟨false, true, false, false, false, false, false, false, "lifecycle", none,
              true, false, some path, jobClosed, correctRepository, prClosed,
              noLiveStackedChild, trainTerminal, landingRecorded⟩))
/-! ## `repository_access`: core direct/team repository visibility -/

structure RepositoryAccessInput where
  user_present : Bool
  direct_membership : Bool
  team_membership : Bool
  deriving ToJson, FromJson

structure RepositoryAccessOutput where
  accessible : Bool
  deriving ToJson, FromJson, BEq

def repositoryAccess : Model :=
  Model.ofFn "repository_access" .fixture
    (fun (i : RepositoryAccessInput) =>
      ({ accessible := RepositoryAccess.accessible
          ⟨i.user_present, i.direct_membership, i.team_membership⟩ } : RepositoryAccessOutput))
    ([false, true].flatMap fun userPresent =>
      [false, true].flatMap fun direct =>
        [false, true].map fun team => ⟨userPresent, direct, team⟩)

/-! ## `recovery_effect_safety`: automatic recovery decision chain -/

def recoverySemanticsTable : List (RecoveryEffectSafety.Semantics × String) :=
  [(.operatorReview, "operator_review"), (.deterministicIdempotent, "deterministic_idempotent"),
   (.other, "other")]
instance : ToJson RecoveryEffectSafety.Semantics := ⟨enumToJson recoverySemanticsTable⟩
instance : FromJson RecoveryEffectSafety.Semantics := ⟨enumFromJson "repair semantics" recoverySemanticsTable⟩

def recoveryActionTable : List (RecoveryEffectSafety.Action × String) :=
  [(.operatorOnly, "operator_only"), (.rebuildUnit, "rebuild_unit"), (.wait, "wait"),
   (.freshImplementation, "fresh_implementation"), (.resume, "resume"), (.failedStep, "failed_step")]
instance : ToJson RecoveryEffectSafety.Action := ⟨enumToJson recoveryActionTable⟩
instance : FromJson RecoveryEffectSafety.Action := ⟨enumFromJson "recovery action" recoveryActionTable⟩

def plannerActionTable : List (RecoveryEffectSafety.PlannerAction × String) :=
  [(.operatorReview, "operator_review_retryable_failure"), (.rebuildUnit, "rebuild_work_unit"),
   (.retryBudgetExhausted, "retry_budget_exhausted_plan"), (.delayedProviderRetry, "schedule_delayed_provider_retry"),
   (.retryWorkflow, "retry_workflow"), (.resumeFailedStep, "resume_failed_step"),
   (.retryFailedStep, "retry_failed_step")]
instance : ToJson RecoveryEffectSafety.PlannerAction := ⟨enumToJson plannerActionTable⟩
instance : FromJson RecoveryEffectSafety.PlannerAction := ⟨enumFromJson "planner action" plannerActionTable⟩

def dispatchActionTable : List (RecoveryEffectSafety.DispatchAction × String) :=
  [(.none, "none"), (.retryWorkflow, "retry_workflow"), (.resumeFailedStep, "resume_failed_step"),
   (.retryFailedStep, "retry_failed_step"), (.relaunchPreservedMergeTrain, "relaunch_preserved_merge_train")]
instance : ToJson RecoveryEffectSafety.DispatchAction := ⟨enumToJson dispatchActionTable⟩
instance : FromJson RecoveryEffectSafety.DispatchAction := ⟨enumFromJson "dispatch action" dispatchActionTable⟩

structure RecoveryEffectInput where
  semantics : RecoveryEffectSafety.Semantics
  declaration_automatic : Bool
  declaration_in_place : Bool
  policy_allows_in_place : Bool
  policy_allows_recovery : Bool
  action : RecoveryEffectSafety.Action
  retryable : Bool
  kind_allows_in_place : Bool
  preserved_merge_train : Bool
  deriving ToJson, FromJson

structure RecoveryEffectOutput where
  permitted : Bool
  plan_automatic : Bool
  planner_action : RecoveryEffectSafety.PlannerAction
  dispatch_action : RecoveryEffectSafety.DispatchAction
  lifecycle_scheduled : Bool
  deriving ToJson, FromJson

def recoveryEffectSafety : Model :=
  let bools := [true, false]
  Model.ofFn "recovery_effect_safety" .fixture
    (fun (x : RecoveryEffectInput) =>
      let i : RecoveryEffectSafety.Input :=
        ⟨x.semantics, x.declaration_automatic, x.declaration_in_place, x.policy_allows_in_place,
          x.policy_allows_recovery, x.action, x.retryable, x.kind_allows_in_place⟩
      ({ permitted := RecoveryEffectSafety.permitted i,
         plan_automatic := RecoveryEffectSafety.planAutomatic i,
         planner_action := RecoveryEffectSafety.plannerAction i,
         dispatch_action := RecoveryEffectSafety.dispatchAction i false false x.preserved_merge_train,
         lifecycle_scheduled := RecoveryEffectSafety.lifecycleSchedules i } : RecoveryEffectOutput))
    (recoverySemanticsTable.flatMap fun (semantics, _) => bools.flatMap fun automatic =>
      bools.flatMap fun inPlace => bools.flatMap fun policyInPlace => bools.flatMap fun policyRecovery =>
      recoveryActionTable.flatMap fun (action, _) => bools.flatMap fun retryable => bools.flatMap fun kindAllowsInPlace =>
      bools.map fun preservedMergeTrain =>
        ⟨semantics, automatic, inPlace, policyInPlace, policyRecovery, action, retryable, kindAllowsInPlace,
          preservedMergeTrain⟩)

structure BreakGlassInput where
  distributed : Bool
  repair : Bool
  workflow : Bool
  timedOut : Bool
  requested : Bool
  broker : Bool
  healthy : Bool
  elapsed : Nat
  calls : Nat
  deriving ToJson, FromJson

structure BreakGlassOutput where
  needsBroker : Bool
  stop : Bool
  failure : String
  eligible : Bool
  remaining : Bool
  deriving ToJson, FromJson

structure FenceInput where
  running : Bool
  repair : Bool
  affected : Bool
  extra : Bool
  deriving ToJson, FromJson

structure FenceOutput where
  allowMutation : Bool
  allowTransfer : Bool
  reservedKeys : List Nat
  deriving ToJson, FromJson

def breakGlassFence : Model :=
  Model.ofFn "break_glass_fence" .sampled
    (fun (i : FenceInput) =>
      let active := if i.repair then [0] else []
      let subjects := BreakGlass.subjectJobs [1] [if i.affected then [1, 0] else [1]]
      let held : List (Fin 3) := if i.extra then [0, 2] else [0]
      ({ allowMutation := BreakGlass.mayAct active subjects,
         allowTransfer := BreakGlass.canTake i.running i.repair,
         reservedKeys := (BreakGlass.keys 0 1 held).map Fin.val |>.eraseDups } : FenceOutput))
    ([false, true].flatMap fun running =>
      [false, true].flatMap fun repair =>
        [false, true].flatMap fun affected =>
          [false, true].map fun extra => ⟨running, repair, affected, extra⟩)

structure EffectInput where
  tool : String
  field : String
  owners : List Nat
  authorized : Bool
  confirmed : Bool
  ready : Bool
  activeChildren : Bool
  deriving ToJson, FromJson

structure EffectOutput where
  entries : Nat
  deriving ToJson, FromJson

def breakGlassEffects : Model :=
  Model.ofFn "break_glass_effects" .sampled
    (fun (i : EffectInput) =>
      ({ entries := (BreakGlass.journal 1 i.owners i.authorized i.confirmed i.ready i.activeChildren i.tool i.field ["cancel"]).length } : EffectOutput))
    (BreakGlass.stateTools.flatMap fun tool =>
      let fields := if tool == "job_transition" then BreakGlass.jobEvents ++ ["reset_from_scratch"]
        else if tool == "set_column" then BreakGlass.columns ++ ["state"]
        else if tool == "workflow_transition" then BreakGlass.workflowEvents ++
          ["start", "succeed", "fail", "block", "resume_from_answer", "reopen", "destroy"]
        else if tool.endsWith "_transition" then ["cancel", "destroy"]
        else [""]
      let representative := fields.headD ""
      (fields.map fun field => ⟨tool, field, [1], true, true, true, false⟩) ++
        [⟨tool, representative, [2], true, true, true, false⟩,
         ⟨tool, representative, [1], false, true, true, false⟩,
         ⟨tool, representative, [1], true, false, true, false⟩] ++
        (if tool == "retire_work_unit" then [⟨tool, representative, [1, 2], true, true, true, false⟩] else []) ++
        (if ["retire_work_unit", "cancel_stale_work", "workflow_transition"].contains tool then
          [⟨tool, representative, [1], true, true, true, true⟩] else []) ++
        (if tool == "set_column" || tool == "workflow_transition" then [⟨tool, representative, [1], true, true, false, false⟩] else []))

structure CompletionInput where
  typed : Bool
  current : Bool
  used : Nat
  approval : Bool
  success : Bool
  clean : Bool
  refused : Bool
  deriving ToJson, FromJson

structure CompletionOutput where
  offered : Bool
  held : Bool
  attempted : List Nat
  reverted : Bool
  deriving ToJson, FromJson

def breakGlassCompletion : Model :=
  Model.ofFn "break_glass_completion" .sampled
    (fun (i : CompletionInput) =>
      let offered := BreakGlass.offer false i.typed i.current i.used [false, false, true] [i.approval]
      let checks : BreakGlass.Validation := ⟨true, true, i.clean, true, true, true⟩
      match BreakGlass.finish checks i.success [1, 2] (if i.refused then [2] else []) with
      | .reconcile => (⟨offered, false, [], false⟩ : CompletionOutput)
      | .held ids ok => ⟨offered, true, ids, ok⟩)
    [⟨false, true, 0, true, true, true, false⟩, ⟨false, true, 0, false, true, false, false⟩,
     ⟨true, true, 0, false, false, true, false⟩, ⟨true, true, 3, false, false, true, true⟩,
     ⟨true, false, 3, true, true, true, false⟩]

def breakGlass : Model :=
  Model.ofFn "break_glass" .sampled
    (fun (i : BreakGlassInput) =>
      let required := BreakGlass.needsBroker i.distributed i.repair i.workflow
      ({ needsBroker := required,
         eligible := BreakGlass.eligible required i.broker i.healthy,
         stop := BreakGlass.stop i.requested i.elapsed i.calls,
         failure := BreakGlass.failure i.timedOut i.elapsed i.calls,
         remaining := BreakGlass.remaining i.elapsed i.calls } : BreakGlassOutput))
    ([false, true].flatMap fun broker =>
      [false, true].flatMap fun healthy =>
        [899, 900].flatMap fun elapsed =>
          [99, 100].flatMap fun calls =>
            [⟨false, true, true, false, false, broker, healthy, elapsed, calls⟩,
             ⟨false, true, false, true, true, broker, healthy, elapsed, calls⟩,
             ⟨false, false, true, false, true, broker, healthy, elapsed, calls⟩,
             ⟨true, false, true, true, false, broker, healthy, elapsed, calls⟩])

/-! ## `recovery_retryability`: declaration safety -/

def recoveryRetryabilityActionTable : List (RecoveryRetryability.Action × String) :=
  [(.retryStep, "retry_step"), (.rerunIteration, "rerun_iteration"),
   (.restartGradeLoop, "restart_grade_loop"), (.branch, "branch"), (.other, "other")]
instance : ToJson RecoveryRetryability.Action := ⟨enumToJson recoveryRetryabilityActionTable⟩
instance : FromJson RecoveryRetryability.Action :=
  ⟨enumFromJson "recovery retryability action" recoveryRetryabilityActionTable⟩

structure RecoveryRetryabilityInput where
  action : RecoveryRetryability.Action
  automatic : Bool
  retryable : Bool
  deriving ToJson, FromJson

structure RecoveryRetryabilityOutput where
  retry_action : Bool
  valid : Bool
  deriving ToJson, FromJson

def recoveryRetryability : Model :=
  Model.ofFn "recovery_retryability" .fixture
    (fun (i : RecoveryRetryabilityInput) =>
      ({ retry_action := RecoveryRetryability.retryAction i.action,
         valid := RecoveryRetryability.valid ⟨i.action, i.automatic, i.retryable⟩ }
        : RecoveryRetryabilityOutput))
    (recoveryRetryabilityActionTable.flatMap fun (action, _) =>
      [false, true].flatMap fun automatic =>
        [false, true].map fun retryable => ⟨action, automatic, retryable⟩)
/-! ## `platform_identity_linking`: `PlatformIdentityLinking.consume` -/

structure PlatformIdentityLinkingInput where
  fresh_before : Bool
  matching_platform : Bool
  /-- 0 absent, 1 token user, 2 another user. -/
  owner_before : Nat
  deriving ToJson, FromJson

structure PlatformIdentityLinkingOutput where
  outcome : String
  fresh_after : Bool
  owner_after : Nat
  deriving ToJson, FromJson

def platformIdentityLinking : Model :=
  Model.ofFn "platform_identity_linking" .fixture
    (fun (i : PlatformIdentityLinkingInput) =>
      let token : PlatformIdentityLinking.Token := ⟨1, 10, i.fresh_before⟩
      let owner := if i.owner_before = 0 then none else some i.owner_before
      let (state, outcome) := PlatformIdentityLinking.consume ⟨token, owner⟩ ⟨if i.matching_platform then 10 else 20⟩
      ({ outcome := match outcome with
          | .linked => "linked" | .alreadyLinked => "already_linked" | .invalid => "invalid"
         fresh_after := state.token.fresh
         owner_after := state.owner.getD 0 } : PlatformIdentityLinkingOutput))
    ([true, false].flatMap fun fresh => [true, false].flatMap fun matching =>
      [0, 1, 2].map fun owner => ⟨fresh, matching, owner⟩)

def pendingActionMootEventTable : List (PendingActionMoot.Event × String) :=
  [(.withdraw, "withdraw"), (.lapse, "lapse"), (.supersede, "supersede")]
instance : ToJson PendingActionMoot.Event := ⟨enumToJson pendingActionMootEventTable⟩
instance : FromJson PendingActionMoot.Event :=
  ⟨enumFromJson "pending action moot event" pendingActionMootEventTable⟩

structure PendingActionMootInput where
  event : PendingActionMoot.Event
  deriving ToJson, FromJson

structure PendingActionMootOutput where
  state : String
  card_pending : Bool
  can_confirm : Bool
  deriving ToJson, FromJson

def pendingActionMoot : Model :=
  Model.ofFn "pending_action_moot" .fixture
    (fun (i : PendingActionMootInput) =>
      let settled := PendingActionMoot.settle i.event
      ({ state := if settled.phase = .cancelled then "cancelled" else "other",
         card_pending := PendingActionMoot.cardPending settled,
         can_confirm := PendingActionMoot.canConfirm settled } : PendingActionMootOutput))
    (pendingActionMootEventTable.map fun (event, _) => ⟨event⟩)

def pushContextTable : List (PushOwnership.Context × String) :=
  [(.workflow, "workflow"), (.chat, "chat")]
instance : ToJson PushOwnership.Context := ⟨enumToJson pushContextTable⟩
instance : FromJson PushOwnership.Context := ⟨enumFromJson "push context" pushContextTable⟩

def pushTargetTable : List (PushOwnership.Target × String) :=
  [(.defaultBranch, "default"), (.nondefaultBranch, "nondefault")]
instance : ToJson PushOwnership.Target := ⟨enumToJson pushTargetTable⟩
instance : FromJson PushOwnership.Target := ⟨enumFromJson "push target" pushTargetTable⟩

/-! ## `local_mode_confirmation`: confirmed daemon/workspace and owner turn -/

structure LocalModeConfirmationInput where
  daemon_matches : Bool
  workspace_matches : Bool
  turn_message_matches : Bool
  turn_author_matches : Bool
  owner_started : Bool
  deriving ToJson, FromJson

structure LocalModeConfirmationOutput where
  executes : Bool
  deriving ToJson, FromJson

def localModeConfirmation : Model :=
  Model.ofFn "local_mode_confirmation" .fixture
    (fun (i : LocalModeConfirmationInput) =>
      let confirmed : LocalModeConfirmation.Scope := ⟨0, 0, 0, 0⟩
      let current : LocalModeConfirmation.Scope :=
        ⟨if i.daemon_matches then 0 else 1,
         if i.workspace_matches then 0 else 1,
         if i.turn_message_matches then 0 else 1,
         if i.turn_author_matches then 0 else 1⟩
      let owner := if i.owner_started then current.turnAuthor else current.turnAuthor + 1
      ({ executes := LocalModeConfirmation.mayExecute confirmed current owner } : LocalModeConfirmationOutput))
    ([true, false].flatMap fun daemon => [true, false].flatMap fun workspace =>
      [true, false].flatMap fun message => [true, false].flatMap fun author =>
        [true, false].map fun owner => ⟨daemon, workspace, message, author, owner⟩)

/-! ## Codecs for the models' enumerations -/

def autoApprovalJobTable : List (AutoApproval.J × String) :=
  [(.running, "running"), (.implemented, "implemented"), (.approved, "approved"), (.failed, "failed")]
instance : ToJson AutoApproval.J := ⟨enumToJson autoApprovalJobTable⟩
instance : FromJson AutoApproval.J := ⟨enumFromJson "job state" autoApprovalJobTable⟩

def ancestryTable : List (TrainEvidence.Anc × String) :=
  [(.ancestor, "ancestor"), (.notAncestor, "not_ancestor"), (.indeterminate, "indeterminate")]
instance : ToJson TrainEvidence.Anc := ⟨enumToJson ancestryTable⟩
instance : FromJson TrainEvidence.Anc := ⟨enumFromJson "ancestry" ancestryTable⟩

/-- An Epic child's implementation Workflow; the model's `done` is Ruby's
`succeeded`. -/
def epicWorkflowTable : List (EpicTurn.W × String) :=
  [(.queued, "queued"), (.running, "running"), (.failed, "failed"), (.done, "succeeded")]
instance : ToJson EpicTurn.W := ⟨enumToJson epicWorkflowTable⟩
instance : FromJson EpicTurn.W := ⟨enumFromJson "workflow state" epicWorkflowTable⟩

def epicChildTable : List (EpicTransitions.Child × String) :=
  [(.held, "held"), (.queuedUnstarted, "queued_unstarted"), (.started, "started"),
   (.closedSuccess, "closed_success"), (.closedFailure, "closed_failure")]
instance : ToJson EpicTransitions.Child := ⟨enumToJson epicChildTable⟩
instance : FromJson EpicTransitions.Child := ⟨enumFromJson "Epic child state" epicChildTable⟩

def stepKindTable : List (ReadySet.K × String) := [(.serial, "serial"), (.parallel, "parallel")]
instance : ToJson ReadySet.K := ⟨enumToJson stepKindTable⟩
instance : FromJson ReadySet.K := ⟨enumFromJson "step kind" stepKindTable⟩

/-- A Step's state; the model's `done` is Ruby's `succeeded`. -/
def stepStateTable : List (ReadySet.St × String) := [(.queued, "queued"), (.running, "running"), (.done, "succeeded")]
instance : ToJson ReadySet.St := ⟨enumToJson stepStateTable⟩
instance : FromJson ReadySet.St := ⟨enumFromJson "step state" stepStateTable⟩

def verdictTable : List (PluginDeletion.Verdict × String) :=
  [(.safe, "safe"), (.needsRun, "needs_run"), (.broken, "broken")]
instance : ToJson PluginDeletion.Verdict := ⟨enumToJson verdictTable⟩
instance : FromJson PluginDeletion.Verdict := ⟨enumFromJson "verdict" verdictTable⟩

/-- A node's owner: `"core"`, or `"p<n>"` for plugin `n`. -/
instance : ToJson PluginDeletion.Owner where
  toJson
    | .core => "core"
    | .plugin p => toJson s!"p{p}"

instance : FromJson PluginDeletion.Owner where
  fromJson? j := do
    let name ← j.getStr?
    if name == "core" then pure .core
    else match (name.drop 1).toNat? with
      | some p => if name.startsWith "p" then pure (.plugin p) else throw s!"unknown owner {name.quote}"
      | none => throw s!"unknown owner {name.quote}"

def githubReviewStateTable : List (GithubStandingApprovals.State × String) :=
  [(.approved, "approved"), (.changesRequested, "changes_requested"),
   (.dismissed, "dismissed"), (.commented, "commented")]

def chatTriggerTable : List (ChatTurns.Trigger × String) :=
  [(.user, "user"), (.wakeup, "wakeup"), (.pendingAction, "pending_action"),
   (.system, "system"), (.coworker, "coworker")]
instance : ToJson ChatTurns.Trigger := ⟨enumToJson chatTriggerTable⟩
instance : FromJson ChatTurns.Trigger := ⟨enumFromJson "chat trigger" chatTriggerTable⟩

def wakeupStatusTable : List (ChatTurns.WakeupStatus × String) :=
  [(.pending, "pending"), (.fired, "fired"), (.cancelled, "cancelled")]
instance : ToJson ChatTurns.WakeupStatus := ⟨enumToJson wakeupStatusTable⟩
instance : FromJson ChatTurns.WakeupStatus := ⟨enumFromJson "wakeup status" wakeupStatusTable⟩

/-! ## `chat_turns`: turn-specific liveness and `ChatSession` turn ownership -/

structure ChatTurnsInput where
  trigger : ChatTurns.Trigger
  own_job : Bool
  own_agent : Bool
  deriving ToJson, FromJson

structure ChatTurnsOutput where
  dead : Bool
  replacement_accepted : Bool
  other_end_preserves : Bool
  own_end_clears : Bool
  old_accepted : Bool
  fresh_accepted : Bool
  repeat_preserves : Bool
  deriving ToJson, FromJson

def chatTurns : Model :=
  Model.ofFn "chat_turns" .fixture
    (fun (i : ChatTurnsInput) =>
      let current : ChatTurns.Turn := ⟨1, i.trigger⟩
      let candidate : ChatTurns.Turn := ⟨2, .user⟩
      let state : ChatTurns.State :=
        { current := some current
          jobs := if i.own_job then [current.id] else []
          agents := if i.own_agent then [current.id] else []
          failed := [] }
      let fresh : ChatTurns.Turn := ⟨3, .user⟩
      let restored := ChatTurns.run state [.archive, .restore (some candidate.id)]
      let resumed := ChatTurns.step restored (.begin fresh)
      ({ old_accepted := (ChatTurns.step restored (.begin candidate)).current == some candidate,
         fresh_accepted := resumed.current == some fresh,
         repeat_preserves := decide (ChatTurns.step resumed (.restore (some fresh.id)) = resumed),
         dead := ChatTurns.dead state current,
         replacement_accepted := (ChatTurns.step state (.begin candidate)).current == some candidate,
         other_end_preserves := (ChatTurns.endTurn state candidate.id).current == some current,
         own_end_clears := (ChatTurns.endTurn state current.id).current == none } : ChatTurnsOutput))
    (chatTriggerTable.flatMap fun (trigger, _) =>
      [true, false].flatMap fun job => [true, false].map fun agent => ⟨trigger, job, agent⟩)

/-! ## `turn_flag`: `ChatTurnJob`'s pre-claim exit settles the busy flag -/

structure TurnFlagInput where
  /-- `bridge`, `refused` (begin_turn_for! returned false) or `exception` -/
  exit : String
  claimed : Bool
  other_job : Bool
  deriving ToJson, FromJson

structure TurnFlagOutput where
  turn_in_flight : Bool
  deriving ToJson, FromJson

def turnFlag : Model :=
  Model.ofFn "turn_flag" .fixture
    (fun (i : TurnFlagInput) => ({ turn_in_flight := TurnFlag.settledFlag i.claimed i.other_job } : TurnFlagOutput))
    ((["bridge", "exception"].flatMap fun exit =>
        [true, false].flatMap fun claimed => [true, false].map fun other => ⟨exit, claimed, other⟩) ++
      -- begin_turn_for! refuses only while a live turn is claimed.
      ([true, false].map fun other => ⟨"refused", true, other⟩))

/-! ## `wakeup_delivery`: overdue sweep and locked fire decision -/

structure WakeupDeliveryInput where
  status : ChatTurns.WakeupStatus
  due : Bool
  deleted : Bool
  turn_in_flight : Bool
  agent_busy : Bool
  delivery_succeeds : Bool
  deriving ToJson, FromJson

structure WakeupDeliveryOutput where
  sweep_enqueues : Bool
  status_after_fire : ChatTurns.WakeupStatus
  fire_requeues : Bool
  status_after_cancel : ChatTurns.WakeupStatus
  status_after_chat_delete : ChatTurns.WakeupStatus
  deriving ToJson, FromJson

def wakeupDelivery : Model :=
  Model.ofFn "wakeup_delivery" .fixture
    (fun (i : WakeupDeliveryInput) =>
      let state : ChatTurns.WakeupState :=
        { status := i.status, due := i.due, queued := true,
          available := !(i.turn_in_flight || i.agent_busy),
          deleted := i.deleted, deliverySucceeds := i.delivery_succeeds }
      let swept := ChatTurns.sweepWakeup { state with queued := false }
      let fired := ChatTurns.fireWakeup state
      let cancelled := ChatTurns.wakeupStep state .cancel
      ({ sweep_enqueues := swept.queued,
         status_after_fire := fired.status,
         fire_requeues := fired.status == .pending && fired.queued,
         status_after_cancel := cancelled.status,
         status_after_chat_delete := cancelled.status } : WakeupDeliveryOutput))
    (wakeupStatusTable.flatMap fun (status, _) =>
      [true, false].flatMap fun due =>
        [true, false].flatMap fun deleted =>
          [true, false].flatMap fun turnInFlight =>
            [true, false].flatMap fun agentBusy =>
              [true, false].map fun succeeds =>
                ⟨status, due, deleted, turnInFlight, agentBusy, succeeds⟩)

/-! ## `auto_approval`: `AutoApprovalRule#approve_after_grader_success!` -/

/-! ## `execution_ownership`: `RunJob#execution_owner_consistent?` -/

structure ExecutionOwnershipInput where
  run_matches_workflow : Bool
  workflow_is_creator : Bool
  owner_present : Bool
  workflow_is_owner : Bool
  deriving ToJson, FromJson

structure ExecutionOwnershipOutput where
  consistent : Bool
  deriving ToJson, FromJson

def executionOwnership : Model :=
  Model.ofFn "execution_ownership" .fixture
    (fun (i : ExecutionOwnershipInput) =>
      ({ consistent := ExecutionOwnership.ownerConsistentFacts i.run_matches_workflow
          i.workflow_is_creator i.owner_present i.workflow_is_owner } : ExecutionOwnershipOutput))
    ([true, false].flatMap fun r => [true, false].flatMap fun c =>
      [true, false].flatMap fun p => [true, false].map fun o => ⟨r, c, p, o⟩)

structure AutoApprovalInput where
  job_state : AutoApproval.J
  pull_request : Bool
  /-- A Step of the grader's Workflow is still queued, running or blocked. -/
  steps_remaining : Bool
  deriving ToJson, FromJson

structure AutoApprovalOutput where
  job_state_after : AutoApproval.J
  deriving ToJson, FromJson

/-- As `AutoApproval.approve`: the Job's state afterwards, for every Job
state, with and without a PR, with and without Steps left to run. -/
def autoApproval : Model :=
  Model.ofFn "auto_approval" .fixture
    (fun (i : AutoApprovalInput) =>
      ({ job_state_after := AutoApproval.approve i.pull_request i.steps_remaining i.job_state } : AutoApprovalOutput))
    (autoApprovalJobTable.flatMap fun (job, _) =>
      [true, false].flatMap fun pr => [false, true].map fun remaining => ⟨job, pr, remaining⟩)

/-! ## `train_evidence`: `Steps::MergeTrainLand#member_landed?` -/

structure TrainEvidenceInput where
  recorded : Bool
  ancestry : TrainEvidence.Anc
  recent_build : Bool
  patch_equivalent : Bool
  rebased_into_integration : Bool
  deriving ToJson, FromJson

structure TrainEvidenceOutput where
  landed : Bool
  deriving ToJson, FromJson

/-- As `TrainEvidence.landed`, over every combination of its evidence. -/
def trainEvidence : Model :=
  Model.ofFn "train_evidence" .fixture
    (fun (i : TrainEvidenceInput) =>
      let m : TrainEvidence.Member :=
        { recorded := i.recorded, anc := i.ancestry, recentBuild := i.recent_build,
          patchEquivalent := i.patch_equivalent, rebasedIntoIntegration := i.rebased_into_integration }
      ({ landed := TrainEvidence.landed m } : TrainEvidenceOutput))
    (TrainEvidence.allMembers.map fun m =>
      ⟨m.recorded, m.anc, m.recentBuild, m.patchEquivalent, m.rebasedIntoIntegration⟩)

/-! ## Repair of a recorded train in order [3, 1, 2]. The observations
    vary independently around a successful repair. Job 1 owns the edge,
    Job 2 is the optional conflict and Job 4 is outside the train. -/
structure TrainRepairInput where
  eject : Bool := false
  parent : Option Nat := none
  merged : Bool := false
  target : Option Nat := none
  pending : Bool := false
  succeeded : Bool := false
  overridden : Bool := false
  approved : Bool := true
  recorded : Option Nat := some 1
  live : Nat := 1
  fetched : Nat := 1
  openPR : Bool := true
  mergeable : Bool := true
  authenticated : Bool := true
  active : Bool := false
  occupied : Bool := false
  deriving ToJson, FromJson

structure TrainRepairOutput where
  retained : List Nat
  ordered : Bool
  verified : Bool
  built : Bool
  reserved : Bool
  deriving ToJson, FromJson

def trainRepair : Model :=
  Model.ofFn "train_repair" .fixture
    (fun (i : TrainRepairInput) =>
      let xs := [3, 1, 2]
      let kept := if i.eject then TrainOrder.eject xs 2 else xs
      let edges := if i.target.isSome || i.pending then
          [TrainOrder.Edge.mk i.target i.pending i.succeeded] else []
      let req := fun j => if j == 1 then
          TrainOrder.Requirements.mk i.parent i.merged i.overridden edges else
          TrainOrder.Requirements.mk none false false []
      let r : TrainEvidence.Rebuild := ⟨i.recorded, i.live, i.fetched, i.approved, i.openPR, i.mergeable, i.authenticated⟩
      ({ retained := kept
         ordered := TrainOrder.recordedOrder kept (if i.eject then [2] else []) req
         verified := TrainEvidence.verified r i.eject
         built := r.recordedHead == some r.fetchedHead
         reserved := MergeExclusion.admitRepair true i.active i.occupied false true } : TrainRepairOutput))
    [ {}, { eject := true }, { parent := some 3 }, { parent := some 2 },
      { parent := some 4, merged := true }, { eject := true, parent := some 2, overridden := true },
      { target := some 3 }, { target := some 2, succeeded := true },
      { eject := true, target := some 2, succeeded := true },
      { eject := true, target := some 2, overridden := true },
      { pending := true }, { target := some 4 }, { target := some 4, succeeded := true },
      { approved := false }, { recorded := none }, { live := 2 }, { fetched := 2 },
      { openPR := false }, { mergeable := false }, { eject := true, mergeable := false, approved := false },
      { authenticated := false }, { authenticated := false, eject := true },
      { eject := true, openPR := false }, { eject := true, live := 2 },
      { active := true }, { occupied := true }, { active := true, occupied := true } ]

/-! ## `landing_grade_retirement`: retiring stale grader Step chains -/

inductive LandingRetirementShape where
  | ordinaryLand | landAfterRebase | foreignBeforeLand | noLand
  deriving DecidableEq, Repr

def landingRetirementShapeTable : List (LandingRetirementShape × String) :=
  [(.ordinaryLand, "ordinary_land"), (.landAfterRebase, "land_after_rebase"),
   (.foreignBeforeLand, "foreign_before_land"), (.noLand, "no_land")]

instance : ToJson LandingRetirementShape := ⟨enumToJson landingRetirementShapeTable⟩
instance : FromJson LandingRetirementShape := ⟨enumFromJson "chain_shape" landingRetirementShapeTable⟩

inductive EvidenceBinding where | none | stale | integration
  deriving DecidableEq, Repr

def evidenceBindingTable : List (EvidenceBinding × String) :=
  [(.none, "none"), (.stale, "stale"), (.integration, "integration")]

instance : ToJson EvidenceBinding := ⟨enumToJson evidenceBindingTable⟩
instance : FromJson EvidenceBinding := ⟨enumFromJson "evidence_binding" evidenceBindingTable⟩

def validationEvidence : EvidenceBinding → LandingGradeRetirement.ValidationEvidence
  | .none => ⟨none⟩
  | .stale => ⟨some .staleIntegration⟩
  | .integration => ⟨some .rebasedIntegration⟩

def retirementStep (kind : LandingGradeRetirement.Kind) (inLoop skippable : Bool) : LandingGradeRetirement.Step :=
  { kind, inLoop, skippable }

def retirementChain : LandingRetirementShape → List LandingGradeRetirement.Step
  | .ordinaryLand =>
      [retirementStep .barrier true false, retirementStep .grader true true, retirementStep .barrier true true,
       retirementStep .land false false]
  | .landAfterRebase =>
      [retirementStep .grader true true, retirementStep .barrier true true, retirementStep .landAfterRebase false false]
  | .foreignBeforeLand =>
      [retirementStep .grader true true, retirementStep .unrelated false false, retirementStep .land false false]
  | .noLand => [retirementStep .grader true true, retirementStep .barrier true true]

structure LandingRetirementInput where
  chain_shape : LandingRetirementShape
  base_moved : Bool
  evidence_binding : EvidenceBinding
  run_active : Bool
  deriving ToJson, FromJson

structure LandingRetirementOutput where
  land_found : Bool
  no_unsuperseded_barrier : Bool
  stale_tail_clear : Bool
  base_moved_recovery : Bool
  evidence_matches_integration : Bool
  merged : Bool
  deriving ToJson, FromJson

def landingGradeRetirement : Model :=
  Model.ofFn "landing_grade_retirement" .fixture
    (fun (i : LandingRetirementInput) =>
      let chain := retirementChain i.chain_shape
      let after := LandingGradeRetirement.retired i.base_moved chain
      let builtBase := if i.base_moved then LandingGradeRetirement.Sha.oldBase else .newBase
      let outcome := LandingGradeRetirement.land ⟨builtBase, .newBase, .rebasedIntegration,
        validationEvidence i.evidence_binding, i.run_active⟩
      LandingRetirementOutput.mk
        (Option.isSome (LandingGradeRetirement.landAfterLoop chain))
        (LandingGradeRetirement.noUnsupersededBarrier after)
        (LandingGradeRetirement.staleTailClear after)
        (outcome = .baseMovedRecovery)
        ((validationEvidence i.evidence_binding).sha = some .rebasedIntegration)
        (outcome = .merged))
    (landingRetirementShapeTable.flatMap fun (shape, _) =>
      [false, true].flatMap fun moved => evidenceBindingTable.flatMap fun (evidence, _) =>
        [false, true].map fun active => ⟨shape, moved, evidence, active⟩)

/-! ## `epic_turn`: `StepDispatcher.epic_sibling_blocking?` -/

structure EpicTurnInput where
  /-- Each child's implementation Workflow, in creation order. -/
  states : List EpicTurn.W
  /-- The sibling each child's Job waits on (an unsatisfied JobDependency),
  if any. Always one of the 13 chains a linear Epic admits. -/
  waits_on : List (Option Nat)
  candidate : Nat
  deriving ToJson, FromJson

structure EpicTurnOutput where
  may_start : Bool
  deriving ToJson, FromJson

/-- `waits_on` as the model's relation, or none when it is malformed. -/
def epicWaits (k : Nat) (ws : List (Option Nat)) : Option (Fin k → Option (Fin k)) :=
  if hl : ws.length = k then
    if ws.all (fun o => match o with | none => true | some j => j < k) then
      some fun i => match ws[i.val]'(by omega) with
        | none => none
        | some j => if h : j < k then some ⟨j, h⟩ else none
    else none
  else none

/-- As `EpicTurn.mayStartW` (the Ruby's `!epic_sibling_blocking?`), for a linear
Epic of three children, every state of each child's Workflow, every chain of
Job dependencies the Epic admits, and every queued candidate. -/
def epicTurn : Model :=
  let states := epicWorkflowTable.map (·.1)
  let chains : List (List (Option Nat)) :=
    (EpicTurn.validWaits 3).map fun w => (List.finRange 3).map fun i => (w i).map (·.val)
  Model.ofPartial "epic_turn" .fixture
    (fun (i : EpicTurnInput) =>
      if h : i.candidate < i.states.length then
        match epicWaits i.states.length i.waits_on with
        | some w => .ok ({ may_start := EpicTurn.mayStartW (fun k : Fin i.states.length => i.states[k]) w ⟨i.candidate, h⟩ } :
            EpicTurnOutput)
        | none => .error s!"waits_on must name one of {i.states.length} children per child"
      else .error s!"candidate {i.candidate} is not one of {i.states.length} children")
    (states.flatMap fun a => states.flatMap fun b => states.flatMap fun c =>
      let l := [a, b, c]
      chains.flatMap fun ws =>
        (List.range 3).filterMap fun i => if l[i]? == some .queued then some ⟨l, ws, i⟩ else none)

/-! ## `epic_transitions`: `Epic` lifecycle methods -/

inductive EpicTransitionAction where | complete | autoComplete | archive | unstart
  deriving DecidableEq, Repr

def epicTransitionActionTable : List (EpicTransitionAction × String) :=
  [(.complete, "complete"), (.autoComplete, "auto_complete"), (.archive, "archive"), (.unstart, "unstart")]
instance : ToJson EpicTransitionAction := ⟨enumToJson epicTransitionActionTable⟩
instance : FromJson EpicTransitionAction := ⟨enumFromJson "Epic transition action" epicTransitionActionTable⟩

structure EpicTransitionsInput where
  action : EpicTransitionAction
  children : List EpicTransitions.Child
  actor_allowed : Bool
  deriving ToJson, FromJson

structure EpicTransitionsOutput where
  is_complete : Bool
  epic_state : String
  children_after : List EpicTransitions.Child
  deriving ToJson, FromJson

def epicStateName : EpicTransitions.EpicState → String
  | .ready => "ready"
  | .inProgress => "in_progress"
  | .done => "done"
  | .archived => "archived"

def epicTransitionsAnswer (i : EpicTransitionsInput) : Except String EpicTransitionsOutput := do
  if h : i.children.length = 2 then
    let child : Fin 2 → EpicTransitions.Child := fun j => i.children[j.val]'(by omega)
    let initialState := if i.action = .archive then EpicTransitions.EpicState.ready else .inProgress
    let initial : EpicTransitions.World 2 := ⟨initialState, child, fun _ => none⟩
    let after := match i.action with
      | .complete => initial
      | .autoComplete => EpicTransitions.autoComplete i.actor_allowed initial
      | .archive => EpicTransitions.archive initial
      | .unstart => EpicTransitions.unstart initial
    let completeAnswer := EpicTransitions.complete initial
    let epicStateAnswer := epicStateName after.epic
    let childrenAnswer := (List.finRange 2).map fun j => after.child j
    pure ⟨completeAnswer, epicStateAnswer, childrenAnswer⟩
  else throw "epic_transitions requires exactly two children"

/-- Every combination of two abstract child states, for every transition.
`actor_allowed` varies only for auto-completion, where Ruby reads it. -/
def epicTransitions : Model :=
  let children := epicChildTable.map (·.1)
  let pairs := children.flatMap fun a => children.map fun b => [a, b]
  Model.ofPartial "epic_transitions" .fixture epicTransitionsAnswer
    (epicTransitionActionTable.flatMap fun (action, _) =>
      pairs.flatMap fun cs =>
        (if action = .autoComplete then [true, false] else [true]).map fun allowed => ⟨action, cs, allowed⟩)

/-! ## `orphaned_queue_job`: `WorkEngine::Reconciler#orphaned_queue_job?` -/

structure OrphanedQueueJobInput where
  ready : Bool
  claimed : Bool
  scheduled : Bool
  blocked : Bool
  failed : Bool
  old : Bool
  deriving ToJson, FromJson

structure OrphanedQueueJobOutput where
  orphaned : Bool
  deriving ToJson, FromJson

/-- As `QueueExecution.orphaned`, over every combination of the five
SolidQueue execution flags and the job's age. -/
def orphanedQueueJob : Model :=
  let bools := [true, false]
  Model.ofFn "orphaned_queue_job" .fixture
    (fun (i : OrphanedQueueJobInput) =>
      let flags : QueueExecution.Flags :=
        { ready := i.ready, claimed := i.claimed, scheduled := i.scheduled, blocked := i.blocked, failed := i.failed }
      ({ orphaned := QueueExecution.orphaned flags i.old } : OrphanedQueueJobOutput))
    (bools.flatMap fun r => bools.flatMap fun c => bools.flatMap fun s => bools.flatMap fun b =>
      bools.flatMap fun f => bools.map fun old => ⟨r, c, s, b, f, old⟩)

/-! ## `review_barrier`: `Workflows::ImmutableReviewHeadBarrier.satisfied_for?` -/

structure ReviewBarrierInput where
  tracked_head : Bool
  succeeded : Bool
  approved : Bool
  reacted_without_head_change : Bool
  exhausted_for_head : Bool
  overridden : Bool
  deriving ToJson, FromJson

structure ReviewBarrierOutput where
  satisfied : Bool
  deriving ToJson, FromJson

/-- As `ReviewBarrier.satisfied` for one required review, over every
combination of its evidence. -/
def reviewBarrier : Model :=
  Model.ofFn "review_barrier" .fixture
    (fun (i : ReviewBarrierInput) =>
      let e : ReviewBarrier.Evidence :=
        { tracked := i.tracked_head, succeeded := i.succeeded, approved := i.approved,
          reactedWithoutHeadChange := i.reacted_without_head_change, exhaustedForHead := i.exhausted_for_head,
          overridden := i.overridden }
      ({ satisfied := ReviewBarrier.satisfied e } : ReviewBarrierOutput))
    (ReviewBarrier.allEvidence.map fun e =>
      ⟨e.tracked, e.succeeded, e.approved, e.reactedWithoutHeadChange, e.exhaustedForHead, e.overridden⟩)

/-! ## `ready_set`: `StepDispatcher#distributed_ready_set` -/

structure ReadyStepJson where
  kind : ReadySet.K
  state : ReadySet.St
  ready : Bool
  /-- `skippable_queued_step?`: its `skip_if_artifact` is already present. -/
  skippable : Bool
  deriving ToJson, FromJson

structure ReadySetInput where
  steps : List ReadyStepJson
  /-- 0 scans from the start; c > 0 is the position after a Step at position
  c - 1 that just finished. -/
  cursor : Nat
  deriving ToJson, FromJson

structure ReadySetOutput where
  ready_set : List Nat
  /-- Positions the scan skipped in place (`skip_queued_step!`). -/
  skipped : List Nat
  deriving ToJson, FromJson

/-- The ten Step variants the scan distinguishes: serial or parallel, and
queued-ready, queued-not-ready, queued-skippable (ready or not), running or
done. -/
def readyStepVariants : List ReadyStepJson :=
  [ReadySet.K.serial, .parallel].flatMap fun k =>
    [⟨k, .queued, true, false⟩, ⟨k, .queued, false, false⟩, ⟨k, .queued, false, true⟩,
     ⟨k, .running, false, false⟩, ⟨k, .done, false, false⟩]

/-- As `ReadySet.scanS`, for every Workflow of three Steps and every cursor. -/
def readySet : Model :=
  Model.ofFn "ready_set" .fixture
    (fun (i : ReadySetInput) =>
      let steps : List ReadySet.SStep :=
        i.steps.map fun s => ⟨{ k := s.kind, st := s.state, ready := s.ready }, s.skippable⟩
      let (ready, skipped) := ReadySet.scanS steps i.cursor
      ({ ready_set := ready, skipped := skipped } : ReadySetOutput))
    (readyStepVariants.flatMap fun a => readyStepVariants.flatMap fun b => readyStepVariants.flatMap fun c =>
      (List.range 4).map fun cursor => ⟨[a, b, c], cursor⟩)

/-! ## `plugin_deletion`: `Formal::PluginDeletion.verdict` -/

structure PluginDeletionInput where
  /-- Each node's owner, by node index. -/
  owners : List PluginDeletion.Owner
  /-- Whether plugin 1 hard-depends on plugin 0. -/
  dependent : Bool
  target : PluginDeletion.Owner
  edges : List (Nat × Nat)
  unknown_from : List Nat
  deriving ToJson, FromJson

structure PluginDeletionOutput where
  /-- The plugins deleting the target removes (it and its dependents). -/
  removed : List PluginDeletion.Owner
  verdict : PluginDeletion.Verdict
  deriving ToJson, FromJson

def pluginDeletionAnswer (i : PluginDeletionInput) : Except String PluginDeletionOutput :=
  match i.target with
  | .core => .error "the deletion target must be a plugin"
  | .plugin target =>
    let plugins := (i.owners.filterMap fun | .plugin p => some p | .core => none).eraseDups
    let deps : PluginDeletion.PluginDeps := fun q => if i.dependent && q == 1 then [0] else []
    let removed := PluginDeletion.removedPlugins plugins deps target plugins.length
    let g : PluginDeletion.Graph := ⟨fun v => i.owners.getD v .core, i.edges⟩
    .ok { removed := removed.map .plugin, verdict := PluginDeletion.decide_with_unknowns g removed i.unknown_from }

/-- As `PluginDeletion.decide_with_unknowns`, on three nodes owned by core,
plugin 0 and plugin 1: every edge set, both dependency shapes, both deletion
targets, and every choice of at most one node with an unresolved edge. -/
def pluginDeletion : Model :=
  let owners : List PluginDeletion.Owner := [.core, .plugin 0, .plugin 1]
  let pairs := [(0, 1), (0, 2), (1, 0), (1, 2), (2, 0), (2, 1)]
  let edgeSets := (List.range 64).map fun mask => (List.range 6).filterMap fun i =>
    if (mask / (2 ^ i)) % 2 == 1 then pairs[i]? else none
  Model.ofPartial "plugin_deletion" .fixture pluginDeletionAnswer
    ([false, true].flatMap fun dependent => [0, 1].flatMap fun target =>
      edgeSets.flatMap fun edges => [[], [0], [1], [2]].map fun unknownFrom =>
        ⟨owners, dependent, .plugin target, edges, unknownFrom⟩)

/-! ## `signer_prefix`: `Syrus::PluginPackage::Verifier#owns_name?` -/

def signerPrefixTable : List (SignerPrefix.Prefix × String) := [(0, "p0"), (1, "p1"), (2, "p2")]

structure SignerPrefixInput where
  /-- A local upload rather than a registry install. -/
  local_upload : Bool
  /-- The prefix the signing publisher owns in the trust store, if any. -/
  signer_prefix : Option String
  /-- The plugin name's prefix (`TrustStore.name_prefix`). -/
  name_prefix : String
  deriving ToJson, FromJson

structure SignerPrefixOutput where
  accepted : Bool
  deriving ToJson, FromJson

def signerPrefixAnswer (i : SignerPrefixInput) : Except String SignerPrefixOutput := do
  let decode (s : String) := enumFromJson "name prefix" signerPrefixTable (toJson s)
  let signer ← match i.signer_prefix with
    | none => pure none
    | some s => some <$> decode s
  let name ← decode i.name_prefix
  pure { accepted := SignerPrefix.acceptsAfter i.local_upload signer name }

/-- As `SignerPrefix.acceptsAfter`: local or registry, every signer prefix or
none, every name prefix. -/
def signerPrefix : Model :=
  let prefixes := signerPrefixTable.map (·.2)
  Model.ofPartial "signer_prefix" .fixture signerPrefixAnswer
    ([true, false].flatMap fun isLocal => (none :: prefixes.map some).flatMap fun signer =>
      prefixes.map fun name => ⟨isLocal, signer, name⟩)

/-! ## `source_transfer`: interrupted blob resumption -/

structure SourceTransferInput where
  total_chunks : Nat
  stored_chunks : Nat
  blob_matches : Bool
  fingerprint_matches : Bool
  deriving ToJson, FromJson

structure SourceTransferOutput where
  resume_offset : Nat
  committed : Bool
  deriving ToJson, FromJson

def sourceTransfer : Model :=
  Model.ofFn "source_transfer" .fixture
    (fun (i : SourceTransferInput) =>
      let state : SourceTransfer.Transfer :=
        ⟨i.total_chunks, i.stored_chunks, i.blob_matches, i.fingerprint_matches, false⟩
      let retried := SourceTransfer.retryFor (i.total_chunks - i.stored_chunks + 1) state
      ({ resume_offset := SourceTransfer.status state,
         committed := retried.committed } : SourceTransferOutput))
    [⟨3, 1, true, true⟩, ⟨3, 2, true, true⟩]

/-! ## `source_fingerprint`: interrupted tree/manifest installation -/

structure SourceFingerprintInput where
  fail_after_swap : Bool
  deriving ToJson, FromJson

structure SourceFingerprintOutput where
  tree_new : Bool
  status_suppressed : Bool
  deriving ToJson, FromJson

def sourceFingerprint : Model :=
  Model.ofFn "source_fingerprint" .fixture
    (fun (i : SourceFingerprintInput) =>
      let started := SourceFingerprint.step SourceFingerprint.initial .beginInstall
      let stopped := if i.fail_after_swap then SourceFingerprint.step started .swap else started
      ({ tree_new := stopped.treeNew,
         status_suppressed := stopped.installing } : SourceFingerprintOutput))
    [⟨false⟩, ⟨true⟩]

/-! ## `deploy_secret_redaction`: `Steps::Deploy::StreamRedactor` -/

structure DeploySecretRedactionInput where
  cut_mask : Nat
  deriving ToJson, FromJson

structure DeploySecretRedactionOutput where
  safe : Bool
  deriving ToJson, FromJson

def deploySecretRedaction : Model :=
  Model.ofFn "deploy_secret_redaction" .fixture
    (fun (i : DeploySecretRedactionInput) =>
      DeploySecretRedactionOutput.mk
        (DeploySecretRedaction.safe (DeploySecretRedaction.run
          [List.replicate i.cut_mask .ordinary, [.properPrefix, .completeSecret]])))
    ((List.range 16).map fun cutMask => ⟨cutMask⟩)

/-! ## `runtime_result_fence`: `RuntimeSessions::ResultFence#settle` -/

def runtimeStateTable : List (RuntimeResultFence.SessionState × String) :=
  [(.starting, "starting"), (.running, "running"), (.failed, "failed"),
   (.stopping, "stopping"), (.stopped, "stopped")]
instance : ToJson RuntimeResultFence.SessionState := ⟨enumToJson runtimeStateTable⟩
instance : FromJson RuntimeResultFence.SessionState := ⟨enumFromJson "runtime state" runtimeStateTable⟩

def runtimeReasonTable : List (RuntimeResultFence.Reason × String) :=
  [(.sessionTerminal, "session_terminal"), (.operationGenerationChanged, "operation_generation_changed"),
   (.controlLeaseChanged, "control_lease_changed")]
instance : ToJson RuntimeResultFence.Reason := ⟨enumToJson runtimeReasonTable⟩
instance : FromJson RuntimeResultFence.Reason := ⟨enumFromJson "fence reason" runtimeReasonTable⟩

def graderEvidenceTable : List (GraderCollectEvidence.Evidence × String) :=
  [(.passed, "passed"), (.carriedForward, "carried_forward"), (.deduplicated, "deduplicated"),
   (.targetHealth, "target_health"), (.overrideAvailable, "override_available"),
   (.overridden, "overridden"), (.dismissed, "dismissed"), (.failed, "failed"),
   (.infrastructureFailed, "infrastructure_failed")]
instance : ToJson GraderCollectEvidence.Evidence := ⟨enumToJson graderEvidenceTable⟩
instance : FromJson GraderCollectEvidence.Evidence := ⟨enumFromJson "grader evidence" graderEvidenceTable⟩

def emergencyPostEventTable : List (EmergencyLand.PostMergeEvent × String) :=
  [(.mergeLockCleanupFailure, "merge_lock_cleanup_failure"),
   (.auditFailure, "audit_failure"), (.confirmationFailure, "confirmation_failure"),
   (.reportingFailure, "reporting_failure")]
instance : ToJson EmergencyLand.PostMergeEvent := ⟨enumToJson emergencyPostEventTable⟩
instance : FromJson EmergencyLand.PostMergeEvent := ⟨enumFromJson "post-merge event" emergencyPostEventTable⟩

structure RuntimeResultFenceInput where
  opened_operation : Option Nat
  current_operation : Option Nat
  opened_lease : Option Nat
  current_lease : Option Nat
  state : RuntimeResultFence.SessionState
  deriving ToJson, FromJson

structure RuntimeResultFenceOutput where
  usable : Bool
  reason : Option RuntimeResultFence.Reason
  diagnostic : Bool
  logged : Bool
  deriving ToJson, FromJson

def runtimeResultFence : Model :=
  let operations : List (Option Nat) := [none, some 0, some 1]
  Model.ofFn "runtime_result_fence" .fixture
    (fun (i : RuntimeResultFenceInput) =>
      let v := RuntimeResultFence.settle i.opened_operation i.current_operation i.opened_lease i.current_lease i.state
      ({ usable := v.usable, reason := v.reason, diagnostic := v.diagnostic, logged := v.logged } : RuntimeResultFenceOutput))
    (operations.flatMap fun openedOperation => operations.flatMap fun currentOperation =>
      operations.flatMap fun openedLease => operations.flatMap fun currentLease =>
        runtimeStateTable.map fun (state, _) => ⟨openedOperation, currentOperation, openedLease, currentLease, state⟩)

def shardTable : List (RepairReuse.Shard × String) :=
  [(.passed, "passed"), (.testFailed, "test_failed"), (.infrastructureFailed, "infrastructure_failed"),
   (.inconclusive, "inconclusive"), (.cancelled, "cancelled")]
instance : ToJson RepairReuse.Shard := ⟨enumToJson shardTable⟩
instance : FromJson RepairReuse.Shard := ⟨enumFromJson "grader shard" shardTable⟩

structure RerunInput where
  outcomes : List RepairReuse.Shard
  same_snapshot : Bool
  deriving ToJson, FromJson

structure RerunOutput where
  eligible : Bool
  reopened : List Bool
  deriving ToJson, FromJson

/-- All ordered pairs and one mismatching snapshot for each typed outcome. -/
def graderRerun : Model :=
  let shards := shardTable.map (·.1)
  Model.ofFn "grader_rerun" .fixture
    (fun (i : RerunInput) =>
      let batch : List RepairReuse.Member := i.outcomes.zipIdx.map fun (s, n) =>
        ⟨s, n == 0 || i.same_snapshot⟩
      let ok := RepairReuse.accepts batch
      ({ eligible := ok, reopened := batch.map fun m => ok && (RepairReuse.reset m).isNone } : RerunOutput))
    (shards.flatMap fun a => (shards.map fun b => ⟨[a, b], true⟩) ++ [⟨[.testFailed, a], false⟩])

/-! ## `grader_collect_evidence`: `Steps::GraderCollect` pass decision -/

structure GraderCollectInput where
  evidence : List GraderCollectEvidence.Evidence
  ci_covered : Bool
  deriving ToJson, FromJson

structure GraderCollectOutput where
  passes : Bool
  writes_manifest : Bool
  overrides_consumed : Nat
  deriving ToJson, FromJson

/-- As the collector's evidence decision, for plans of one and two required
graders, every evidence category, with and without mapped CI coverage. -/
def graderCollectEvidence : Model :=
  let evidence := graderEvidenceTable.map (·.1)
  let plans := evidence.map (fun a => [a]) ++ evidence.flatMap fun a => evidence.map fun b => [a, b]
  Model.ofFn "grader_collect_evidence" .fixture
    (fun (i : GraderCollectInput) =>
      let v := GraderCollectEvidence.collect i.ci_covered i.evidence
      ({ passes := v.passes, writes_manifest := v.writesManifest,
         overrides_consumed := v.overridesConsumed } : GraderCollectOutput))
    (plans.flatMap fun plan => [false, true].map fun ci => ⟨plan, ci⟩)

/-! ## `emergency_land`: pending action -> confirmation job -> lander -/

structure EmergencyLandInput where
  direct : Bool
  captured_matches : Bool
  current_matches : Bool
  ready : Bool
  github_merged : Bool
  post_merge_event : Option EmergencyLand.PostMergeEvent
  deriving ToJson, FromJson

structure EmergencyLandOutput where
  pending_sha : Nat
  merge_attempted : Bool
  merge_sha : Option Nat
  merged : Bool
  job_failed : Bool
  deriving ToJson, FromJson

/-- Two opaque SHA values suffice to exercise equality and inequality. Every
boolean protocol branch and each single post-merge failure site is enumerated;
the theorem itself quantifies over arbitrary SHA values and event schedules. -/
def emergencyLand : Model :=
  let bools := [false, true]
  let events := none :: emergencyPostEventTable.map (some ∘ Prod.fst)
  Model.ofFn "emergency_land" .fixture
    (fun (i : EmergencyLandInput) =>
      let confirmed := 1
      let captured := if i.captured_matches then confirmed else 2
      let current := if i.current_matches then confirmed else 2
      let schedule := i.post_merge_event.toList
      let output := EmergencyLand.run ⟨i.direct, confirmed, captured, current, i.ready, i.github_merged, schedule⟩
      ({ pending_sha := confirmed, merge_attempted := output.mergeAttempted,
         merge_sha := output.mergeSha, merged := output.merged, job_failed := output.jobFailed }
        : EmergencyLandOutput))
    (bools.flatMap fun direct => bools.flatMap fun captured => bools.flatMap fun current =>
      bools.flatMap fun ready => bools.flatMap fun merged => events.map fun event =>
         ⟨direct, captured, current, ready, merged, event⟩)

/-! ## `push_protection_recovery`: recovery and final publication gates -/

structure PushProtectionRecoveryInput where
  publish : Bool
  owns_ref : Bool
  already_rejected : Bool
  attempts_exhausted : Bool
  anchor_available : Bool
  upstream_contaminated : Bool
  deriving ToJson, FromJson

structure PushProtectionRecoveryOutput where
  decision : String
  deriving ToJson, FromJson

def pushProtectionDecisionName : PushProtectionRecovery.Decision → String
  | .repair => "repair"
  | .quarantine => "quarantine"
  | .operatorReview => "operator_review"
  | .upstream => "upstream"
  | .push => "push"
  | .refuse => "refuse"

def pushProtectionRecovery : Model :=
  let bools := [false, true]
  Model.ofFn "push_protection_recovery" .fixture
    (fun (i : PushProtectionRecoveryInput) =>
      let ref := if i.owns_ref then PushProtectionRecovery.RefOwnership.job else .other
      let answer := if i.publish then
        PushProtectionRecovery.publish ref i.already_rejected
      else
        PushProtectionRecovery.recover ref i.already_rejected i.attempts_exhausted
          i.anchor_available i.upstream_contaminated
      ({ decision := pushProtectionDecisionName answer } : PushProtectionRecoveryOutput))
    (bools.flatMap fun publish => bools.flatMap fun ownsRef => bools.flatMap fun rejected =>
      bools.flatMap fun exhausted => bools.flatMap fun anchor => bools.map fun upstream =>
        ⟨publish, ownsRef, rejected, exhausted, anchor, upstream⟩)

structure PushOwnershipInput where
  context : PushOwnership.Context
  target : PushOwnership.Target
  current_matches_recorded : Bool
  branch_has_job : Bool
  holds_job_claim : Bool
  deriving ToJson, FromJson

structure PushOwnershipOutput where
  decision : String
  deriving ToJson, FromJson

def pushOwnershipDecisionName : PushOwnership.Decision → String
  | .branch => "branch"
  | .tag => "tag"
  | .refuse => "refuse"

/-- Every combination of context, ref class, checkout/record agreement, and
Coding Mode claim (32 cases). -/
def pushOwnership : Model :=
  let bools := [false, true]
  Model.ofFn "push_ownership" .fixture
    (fun (i : PushOwnershipInput) =>
      let attempt : PushOwnership.Attempt :=
        ⟨i.context, i.target, i.current_matches_recorded, i.branch_has_job, i.holds_job_claim⟩
      ({ decision := pushOwnershipDecisionName (PushOwnership.decide attempt) } : PushOwnershipOutput))
    (pushContextTable.flatMap fun (context, _) => pushTargetTable.flatMap fun (target, _) =>
      bools.flatMap fun agrees => bools.flatMap fun hasJob =>
        bools.map fun claim => ⟨context, target, agrees, hasJob, claim⟩)

/-! ## `plugin_removal`: `Admin::PluginSourceBoundaryAudit#removed_plugin_names_for` -/

structure PluginRemovalInput where
  /-- Each plugin's hard dependencies (`depends_on`), by plugin index. -/
  depends_on : List (List Nat)
  target : Nat
  deriving ToJson, FromJson

structure PluginRemovalOutput where
  /-- The plugins removed with the target, in index order. -/
  removed : List Nat
  deriving ToJson, FromJson

/-- As `PluginRemoval.removedSet`, for every dependency relation over three
plugins (chains, forks and cycles) and every target. -/
def pluginRemoval : Model :=
  Model.ofFn "plugin_removal" .fixture
    (fun (i : PluginRemovalInput) =>
      ({ removed := PluginRemoval.removedSet i.depends_on.length (PluginRemoval.depsOf i.depends_on) i.target }
        : PluginRemovalOutput))
    ((PluginRemoval.allRows 3).flatMap fun rows => (List.range 3).map fun target => ⟨rows, target⟩)

/-! ## `github_standing_approvals`: `GithubReviewApprovals.standing_approvals` -/

structure GithubStandingApprovalsInput where
  reviews : List GithubStandingApprovals.Review
  deriving ToJson, FromJson

structure GithubStandingApprovalsOutput where
  standing_reviewers : List Nat
  deriving ToJson, FromJson

def githubStandingApprovals : Model :=
  let reviews := (List.range 2).flatMap fun reviewer =>
    let approvals := [false, true].flatMap fun current =>
      [false, true].map fun human =>
        ({ reviewer, state := .approved, currentHead := current, human } : GithubStandingApprovals.Review)
    let otherVerdicts := [.changesRequested, .dismissed, .commented].map fun state =>
      ({ reviewer, state, currentHead := true, human := true } : GithubStandingApprovals.Review)
    approvals ++ otherVerdicts
  let schedules := [[]] ++ reviews.map (fun a => [a]) ++
    reviews.flatMap fun a => reviews.map fun b => [a, b]
  Model.ofFn "github_standing_approvals" .fixture
    (fun (i : GithubStandingApprovalsInput) =>
      ({ standing_reviewers :=
          (GithubStandingApprovals.standingApprovals i.reviews).map (·.reviewer) }
        : GithubStandingApprovalsOutput))
    (schedules.map fun reviews => ⟨reviews⟩)

/-! ## `force_push_lease`: integration branch publication -/

structure ForcePushLeaseInput where
  read_succeeded : Bool
  remote_present : Bool
  known_head : Bool
  deriving ToJson, FromJson

structure ForcePushLeaseOutput where
  fails : Bool
  force_with_lease : Bool
  deriving ToJson, FromJson

/-- The observable result of `MergeTrainStep#integration_push_lease_args`.
`remote_present` is relevant only when the read succeeded, and `known_head`
only when a remote head was returned. -/
def forcePushLease : Model :=
  let bools := [true, false]
  Model.ofFn "force_push_lease" .fixture
    (fun (i : ForcePushLeaseInput) =>
      let ls : ForcePushLease.LsRemote :=
        if i.read_succeeded then some (if i.remote_present then some 1 else none) else none
      match ForcePushLease.integrationPush ls i.known_head with
      | none => ({ fails := true, force_with_lease := false } : ForcePushLeaseOutput)
      | some (.lease _) => { fails := false, force_with_lease := true }
      | some .plain => { fails := false, force_with_lease := false })
    (bools.flatMap fun read => bools.flatMap fun present => bools.map fun known => ⟨read, present, known⟩)

/-! ## `repository_roles`: Repository role predicates and SQL scopes -/

def repositoryRoleTable : List (Option RepositoryRoles.Role × String) :=
  [(none, "none"), (some .read, "read"), (some .write, "write"), (some .admin, "admin")]

structure RepositoryRolesInput where
  global_admin : Bool
  direct_role : String
  team_role : String
  deriving ToJson, FromJson

structure RepositoryRolesOutput where
  effective_role : String
  member_read : Bool
  member_write : Bool
  member_admin : Bool
  accessible : Bool
  writable : Bool
  policy_scope : Bool
  deriving ToJson, FromJson

def repositoryRolesAnswer (i : RepositoryRolesInput) : Except String RepositoryRolesOutput := do
  let decode (name : String) := enumFromJson "repository role" repositoryRoleTable (toJson name)
  let direct ← decode i.direct_role
  let team ← decode i.team_role
  let effective := RepositoryRoles.effective i.global_admin direct team
  pure {
    effective_role := (repositoryRoleTable.find? (fun pair => pair.1 == effective)).map (fun pair => pair.2) |>.getD "none"
    member_read := RepositoryRoles.atLeast effective .read
    member_write := RepositoryRoles.atLeast effective .write
    member_admin := RepositoryRoles.atLeast effective .admin
    accessible := RepositoryRoles.accessibleSql i.global_admin direct team
    writable := RepositoryRoles.writableSql i.global_admin direct team
    policy_scope := RepositoryRoles.policyScopeSql i.global_admin direct team
  }

def repositoryRoles : Model :=
  let roles := repositoryRoleTable.map (fun pair => pair.2)
  Model.ofPartial "repository_roles" .fixture repositoryRolesAnswer
    ([false, true].flatMap fun globalAdmin => roles.flatMap fun direct =>
      roles.map fun team => ⟨globalAdmin, direct, team⟩)

/-! ## `landing_lane_recipients`: event fanout and RepositoryPolicy::Scope -/

structure LandingLaneRecipientsInput where
  global_admin : Bool
  direct_role : String
  team_role : String
  deriving ToJson, FromJson

structure LandingLaneRecipientsOutput where
  recipient : Bool
  policy_scope : Bool
  deriving ToJson, FromJson

def landingLaneRecipientsAnswer (i : LandingLaneRecipientsInput) : Except String LandingLaneRecipientsOutput := do
  let decode (name : String) := enumFromJson "repository role" repositoryRoleTable (toJson name)
  let direct ← decode i.direct_role
  let team ← decode i.team_role
  pure {
    recipient := LandingLaneRecipients.recipient i.global_admin direct team
    policy_scope := LandingLaneRecipients.policyScope i.global_admin direct team
  }

def landingLaneRecipients : Model :=
  let roles := repositoryRoleTable.map (fun pair => pair.2)
  Model.ofPartial "landing_lane_recipients" .fixture landingLaneRecipientsAnswer
    ([false, true].flatMap fun globalAdmin => roles.flatMap fun direct =>
      roles.map fun team => ⟨globalAdmin, direct, team⟩)

/-! ## `run_queue_routing`: `RunQueueResolver#resolve` -/

inductive RoutingSource | solid | legacy
  deriving DecidableEq, Repr

inductive RoutingStatus | dead | draining | incapable | wrongQueue | baseOnly | resumeOnly | eligible
  deriving DecidableEq, Repr

def routingSourceTable : List (RoutingSource × String) := [(.solid, "solid"), (.legacy, "legacy")]
instance : ToJson RoutingSource := ⟨enumToJson routingSourceTable⟩
instance : FromJson RoutingSource := ⟨enumFromJson "routing source" routingSourceTable⟩

def routingStatusTable : List (RoutingStatus × String) :=
  [(.dead, "dead"), (.draining, "draining"), (.incapable, "incapable"), (.wrongQueue, "wrong_queue"),
   (.baseOnly, "base_only"), (.resumeOnly, "resume_only"), (.eligible, "eligible")]
instance : ToJson RoutingStatus := ⟨enumToJson routingStatusTable⟩
instance : FromJson RoutingStatus := ⟨enumFromJson "routing status" routingStatusTable⟩

def routeTable : List (RunQueueRouting.Route × String) :=
  [(.base, "base"), (.resume, "resume"), (.blocked, "blocked")]
instance : ToJson RunQueueRouting.Route := ⟨enumToJson routeTable⟩
instance : FromJson RunQueueRouting.Route := ⟨enumFromJson "route" routeTable⟩

def routingWorker : RoutingStatus → RunQueueRouting.Worker
  | .dead => ⟨false, false, true, true, true⟩
  | .draining => ⟨true, true, true, true, true⟩
  | .incapable => ⟨true, false, true, true, false⟩
  | .wrongQueue => ⟨true, false, false, false, true⟩
  | .baseOnly => ⟨true, false, true, false, true⟩
  | .resumeOnly => ⟨true, false, false, true, true⟩
  | .eligible => ⟨true, false, true, true, true⟩

structure RunQueueRoutingInput where
  first_source : RoutingSource
  first_status : RoutingStatus
  second_source : RoutingSource
  second_status : RoutingStatus
  resume_requested : Bool
  deriving ToJson, FromJson

structure RunQueueRoutingOutput where
  route : RunQueueRouting.Route
  deriving ToJson, FromJson

def runQueueRouting : Model :=
  Model.ofFn "run_queue_routing" .fixture
    (fun (i : RunQueueRoutingInput) =>
      ({ route := RunQueueRouting.resolve i.resume_requested
          [routingWorker i.first_status, routingWorker i.second_status] } : RunQueueRoutingOutput))
    (routingSourceTable.flatMap fun (firstSource, _) => routingStatusTable.flatMap fun (firstStatus, _) =>
      routingSourceTable.flatMap fun (secondSource, _) => routingStatusTable.flatMap fun (secondStatus, _) =>
        [false, true].map fun resume => ⟨firstSource, firstStatus, secondSource, secondStatus, resume⟩)

/-! ## `git_failure_classification`: structured git probes and push retryability -/

def gitCommandTable : List (GitFailureClassification.Command × String) :=
  [(.read, "read"), (.push, "push")]
instance : ToJson GitFailureClassification.Command := ⟨enumToJson gitCommandTable⟩
instance : FromJson GitFailureClassification.Command := ⟨enumFromJson "git command" gitCommandTable⟩

def gitExitTable : List (GitFailureClassification.Exit × String) := [(.one, "one"), (.die, "die")]
instance : ToJson GitFailureClassification.Exit := ⟨enumToJson gitExitTable⟩
instance : FromJson GitFailureClassification.Exit := ⟨enumFromJson "git exit" gitExitTable⟩

def gitListingTable : List (GitFailureClassification.Listing × String) :=
  [(.reachable, "reachable"), (.missing, "missing"), (.failed, "failed")]
instance : ToJson GitFailureClassification.Listing := ⟨enumToJson gitListingTable⟩
instance : FromJson GitFailureClassification.Listing := ⟨enumFromJson "git listing" gitListingTable⟩

def gitEndpointTable : List (GitFailureClassification.Endpoint × String) :=
  [(.unreachable, "unreachable"), (.serverError, "server_error"), (.denied, "denied"), (.other, "other")]
instance : ToJson GitFailureClassification.Endpoint := ⟨enumToJson gitEndpointTable⟩
instance : FromJson GitFailureClassification.Endpoint := ⟨enumFromJson "git endpoint" gitEndpointTable⟩

def gitDiagnosisName : GitFailureClassification.Diagnosis → String
  | .none => "none" | .transportTransient => "transport_transient" | .authDenied => "auth_denied"
  | .refMissing => "ref_missing" | .pushRejected => "push_rejected"

def gitPushOutcomeName : GitFailureClassification.PushOutcome → String
  | .notAPush => "not_a_push" | .transport => "transport" | .failed => "failed"

structure GitFailureClassificationInput where
  command : GitFailureClassification.Command
  exit : GitFailureClassification.Exit
  remote_ahead : Bool
  listing : GitFailureClassification.Listing
  endpoint : GitFailureClassification.Endpoint
  ref_present : Bool
  deriving ToJson, FromJson

structure GitFailureClassificationOutput where
  diagnosis : String
  push_outcome : String
  deriving ToJson, FromJson

def gitFailureClassification : Model :=
  Model.ofFn "git_failure_classification" .fixture
    (fun (i : GitFailureClassificationInput) =>
      let diagnosis := GitFailureClassification.diagnose i.command i.exit i.remote_ahead
        i.listing i.endpoint i.ref_present
      ({ diagnosis := gitDiagnosisName diagnosis,
         push_outcome := gitPushOutcomeName (GitFailureClassification.classifyPush i.command diagnosis) }
        : GitFailureClassificationOutput))
    (gitCommandTable.flatMap fun (command, _) => gitExitTable.flatMap fun (exit, _) =>
      [false, true].flatMap fun ahead => gitListingTable.flatMap fun (listing, _) =>
      gitEndpointTable.flatMap fun (endpoint, _) => [false, true].map fun refPresent =>
        ⟨command, exit, ahead, listing, endpoint, refPresent⟩)

/-! ## `preview_broker_safety`: authorization of every redirect pair -/

structure PreviewBrokerSafetyInput where
  network_safe : Bool
  same_origin : Bool
  same_method : Bool
  redirect_granted : Bool
  deriving ToJson, FromJson

structure PreviewBrokerSafetyOutput where
  accepted : Bool
  deriving ToJson, FromJson

def previewBrokerSafety : Model :=
  Model.ofFn "preview_broker_safety" .fixture
    (fun (i : PreviewBrokerSafetyInput) =>
      let initial : PreviewBrokerSafety.Pair := ⟨1, 1⟩
      let destination : PreviewBrokerSafety.Pair :=
        ⟨if i.same_origin then 1 else 2, if i.same_method then 1 else 2⟩
      ({ accepted := PreviewBrokerSafety.hopAllowed initial
          ⟨destination, i.network_safe, i.redirect_granted⟩ } : PreviewBrokerSafetyOutput))
    ([false, true].flatMap fun networkSafe =>
      [false, true].flatMap fun sameOrigin =>
        [false, true].flatMap fun sameMethod =>
          [false, true].map fun granted => ⟨networkSafe, sameOrigin, sameMethod, granted⟩)

/-! ## `role_escalation`: role-changing controller actions -/

def roleEscalationSurfaceTable : List (RoleEscalation.Surface × String) :=
  [(.directMembership, "direct_membership"), (.teamMembership, "team_membership"),
   (.teamGrant, "team_grant")]
instance : ToJson RoleEscalation.Surface := ⟨enumToJson roleEscalationSurfaceTable⟩
instance : FromJson RoleEscalation.Surface :=
  ⟨enumFromJson "role escalation surface" roleEscalationSurfaceTable⟩

structure RoleEscalationInput where
  surface : RoleEscalation.Surface
  repository_admin : Bool
  team_owner : Bool
  before_role : String
  requested_role : String
  deriving ToJson, FromJson

structure RoleEscalationOutput where
  accepted : Bool
  effective_role_after : String
  deriving ToJson, FromJson

def roleEscalationAnswer (i : RoleEscalationInput) : Except String RoleEscalationOutput := do
  let decode (name : String) := enumFromJson "repository role" repositoryRoleTable (toJson name)
  let before ← decode i.before_role
  let requested ← decode i.requested_role
  let state : RoleEscalation.State := match i.surface with
    | .directMembership => ⟨before, false, none⟩
    | .teamGrant => ⟨none, true, before⟩
    | .teamMembership => ⟨none, before.isSome, requested⟩
  let action : RoleEscalation.Action := match i.surface with
    | .directMembership | .teamGrant =>
      { surface := i.surface, repositoryAdmin := i.repository_admin,
        teamOwner := i.team_owner, requestedRole := requested }
    | .teamMembership =>
      { surface := i.surface, repositoryAdmin := i.repository_admin,
        teamOwner := i.team_owner, requestedMembership := requested.isSome }
  let accepted := RoleEscalation.authorized action
  let after := RoleEscalation.effectiveRole (RoleEscalation.apply state action)
  pure {
    accepted
    effective_role_after := (repositoryRoleTable.find? (fun pair => pair.1 == after)).map (fun pair => pair.2) |>.getD "none"
  }

def roleEscalation : Model :=
  let roles := repositoryRoleTable.map (fun pair => pair.2)
  let changed := roles.flatMap fun before => roles.filterMap fun requested =>
    if before == requested then none else some (before, requested)
  Model.ofPartial "role_escalation" .fixture roleEscalationAnswer
    (roleEscalationSurfaceTable.flatMap fun (surface, _) =>
      [false, true].flatMap fun repositoryAdmin => [false, true].flatMap fun teamOwner =>
        changed.map fun (before, requested) =>
          ⟨surface, repositoryAdmin, teamOwner, before, requested⟩)

structure RetryOfferInput where
  stored_allows : Bool
  failed_workflow : Bool
  failed_run : Bool
  retry_available : Bool
  exhausted : Bool
  non_retryable : Bool
  job_open : Bool
  active_run : Bool
  preflight_clear : Bool
  failed_step : Bool
  resume_eligible : Bool
  deriving ToJson, FromJson

structure RetryOfferOutput where
  retryable : Bool
  executor_accepts : Bool
  deriving ToJson, FromJson

def retryOfferInputs : List RetryOfferInput :=
  [false, true].flatMap fun stored =>
    [false, true].flatMap fun workflow =>
      [false, true].flatMap fun run =>
        [false, true].flatMap fun available =>
          [false, true].flatMap fun exhausted =>
            [false, true].flatMap fun nonRetryable =>
              [false, true].flatMap fun opened =>
                [false, true].flatMap fun active =>
                  [false, true].flatMap fun preflight =>
                    [false, true].flatMap fun step =>
                      [false, true].map fun eligible =>
                        ⟨stored, workflow, run, available, exhausted, nonRetryable, opened, active,
                          preflight, step, eligible⟩

def retryOffer : Model :=
  Model.ofFn "retry_offer" .fixture
    (fun (i : RetryOfferInput) =>
      let input : RetryOffer.Input :=
        ⟨i.stored_allows, i.failed_workflow, i.failed_run, i.retry_available, i.exhausted, i.non_retryable,
          i.job_open, i.active_run, i.preflight_clear, i.failed_step, i.resume_eligible⟩
      ({ retryable := RetryOffer.retryable input,
         executor_accepts := RetryOffer.executorAccepts input } : RetryOfferOutput))
    retryOfferInputs

structure PairInput where
  state : LegalJobWorkflowPairs.JobState
  kind : LegalJobWorkflowPairs.Kind
  deriving ToJson, FromJson

structure PairOutput where
  after_start : LegalJobWorkflowPairs.JobState
  drift : Bool
  deriving ToJson, FromJson

def legalPairs : Model :=
  open LegalJobWorkflowPairs in
  Model.ofFn "legal_job_workflow_pairs" .fixture
    (fun (i : PairInput) =>
      let state := afterStart i.state i.kind
      (⟨state, reportsDrift true state i.kind⟩ : PairOutput))
    (kinds.flatMap fun k => (launchedFrom k).map fun s => (⟨s, k⟩ : PairInput))

structure OperatorInput where
  previous : Nat
  closed_circuit : Bool
  optional : Bool
  unavailable : Bool
  deriving ToJson, FromJson

structure OperatorOutput where
  budget : Option Nat
  alternate : Bool
  skip : Bool
  deriving ToJson

/-- Healthy source and authorized operator, with an allowed alternative.
Exercise doubling, clamping and exhaustion at the ceiling and all combinations
of review requiredness, typed failure, and alternate circuit state. -/
def operatorRepairs : Model :=
  open ProviderRoutingHolds RepairVocabulary OutcomeOverrideOnce in
  let flags := [false, true]
  Model.ofFn "operator_repairs" .fixture
    (fun (i : OperatorInput) =>
      let route := variantAllows (.alternate true true i.closed_circuit)
      let snapshot : RepairVocabulary.State := { observed := fun g => g != .operatorChoice || route, holderGone := false }
      ({ budget := budgetOffer i.previous, alternate := offered .switchProvider snapshot,
         skip := reviewAllows (.skip i.optional i.unavailable) } : OperatorOutput))
    ([40, 600, 1000].flatMap fun n => flags.flatMap fun c => flags.flatMap fun o =>
      flags.map fun u => ⟨n, c, o, u⟩)

/-- The core decision models, in fixture order. -/
def decisionModels : List Model :=
  [legalPairs, repositoryAccess, branchCleanup, buildEgress, pendingActionMoot, localModeConfirmation, workspaceCheckoutSource, repairWorkspace, chatTurns, chatProviderPin, wakeupDelivery, turnFlag, recoveryEffectSafety, recoveryRetryability, breakGlassFence, breakGlassEffects, breakGlassCompletion, breakGlass, branchTruthPublication, graderFailureAcceptance, platformIdentityLinking, executionOwnership, emergencyLand, autoApproval, trainEvidence, trainRepair, landingGradeRetirement, epicTurn, epicTransitions, orphanedQueueJob, reviewBarrier, readySet, pluginDeletion, pluginRemoval, signerPrefix,
   sourceTransfer, sourceFingerprint, deploySecretRedaction, runtimeResultFence, graderRerun, graderCollectEvidence, githubStandingApprovals, forcePushLease, repositoryRoles, roleEscalation, retryOffer, landingLaneRecipients, pushProtectionRecovery, pushOwnership, runQueueRouting, gitFailureClassification, relaySessionBinding, previewBrokerSafety, operatorRepairs]

-- Every listed input of every model has an answer, and each fixture has the
-- size its spec expects.
#guard decisionModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard decisionModels.map (·.fixtureInputs.length) == [8, 8, 752, 800, 3, 32, 11, 32, 20, 12, 96, 10, 2304, 20, 16, 68, 5, 64, 180, 8, 12, 16, 160, 16, 48, 27, 48, 624, 125, 64, 64, 4000, 1024, 192, 24, 2, 2, 16, 405, 30, 180, 211, 8, 32, 144, 2048, 32, 64, 32, 392, 192, 32, 16, 24]

end Oracle
end SyrusModel
