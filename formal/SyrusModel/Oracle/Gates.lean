import SyrusModel.Kernel.Dependencies
import SyrusModel.ApprovalEffectBacking
import SyrusModel.ClosedIntent
import SyrusModel.WakeupChain
import SyrusModel.SupersededCiRepair
import SyrusModel.InvocationBinding
import SyrusModel.InvocationLiveness
import SyrusModel.RuntimeRelayCallLiveness
import SyrusModel.Oracle.Protocol

/-!
# Gate decisions as oracle models (formal/ORACLE.md, the `fixture` backfill)

Four small decisions that admit, refuse or end work: whether a tool may skip
the generic approval request, whether a WorkIntent ends with its last unit,
whether a chat may schedule another wakeup, and whether a parked CI repair is
moot. As in `SyrusModel.Oracle.Decisions`, each answer is the model's own
definition, each fixture is every small input, and field names are the ones
the specs under `spec/formal/` read.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-! ## `approval_effect`: `Mcp::Tools::AuthorizationSupport.approval_effect_backed?` -/

structure ApprovalEffectInput where
  /-- The descriptor carries a core tool class (`McpToolRegistry`). -/
  core : Bool
  /-- The descriptor sets `approval_effect`. -/
  claims_effect : Bool
  /-- `PendingActions.registered?` for the tool's name. -/
  registered_card : Bool
  /-- `PendingActions.owning_plugin` is the tool's own plugin
  (`PluginRegistry.plugin_name_for` of its provider). -/
  own_card : Bool
  deriving ToJson, FromJson

structure ApprovalEffectOutput where
  /-- The tool runs on "ask" without the generic request. -/
  skips_generic_request : Bool
  deriving ToJson, FromJson

/-- As `ApprovalEffectBacking.skipsAfter`, over every tool. -/
def approvalEffect : Model :=
  Model.ofFn "approval_effect" .fixture
    (fun (i : ApprovalEffectInput) =>
      ({ skips_generic_request :=
          ApprovalEffectBacking.skipsAfter ⟨i.core, i.claims_effect, i.registered_card, i.own_card⟩ }
        : ApprovalEffectOutput))
    (ApprovalEffectBacking.tools.map fun t => ⟨t.core, t.claimsEffect, t.registeredCard, t.ownCard⟩)

/-! ## `closed_intent`: `WorkIntents::TerminalUnitSync#call` -/

/-- How the unit ended. The two cancellations split on whether the reason is
in `SUPERSEDING_CANCEL_REASONS`. -/
def closedIntentOutcomeTable : List (ClosedIntent.Outcome × String) :=
  [(.succeed, "succeeded"), (.fail, "failed"), (.cancelEnding, "cancelled_superseding"),
   (.cancelRelaunch, "cancelled_relaunchable")]
instance : ToJson ClosedIntent.Outcome := ⟨enumToJson closedIntentOutcomeTable⟩
instance : FromJson ClosedIntent.Outcome := ⟨enumFromJson "unit outcome" closedIntentOutcomeTable⟩

structure ClosedIntentInput where
  job_closed : Bool
  /-- Another unit of the same intent is still active. -/
  active_sibling : Bool
  outcome : ClosedIntent.Outcome
  deriving ToJson, FromJson

structure ClosedIntentOutput where
  /-- The intent leaves `requested`: satisfied, failed or cancelled. -/
  intent_ends : Bool
  deriving ToJson, FromJson

/-- One `finish` step of the fixed model, from an open intent whose first unit
is active, with the sibling as the second unit. -/
def closedIntentAnswer (i : ClosedIntentInput) : ClosedIntentOutput :=
  let s : ClosedIntent.S := ⟨i.job_closed, true, [true, i.active_sibling]⟩
  { intent_ends := !(ClosedIntent.step true s (.finish 0 i.outcome)).intentOpen }

def closedIntent : Model :=
  Model.ofFn "closed_intent" .fixture closedIntentAnswer
    ([true, false].flatMap fun closed => [true, false].flatMap fun sibling =>
      ClosedIntent.outcomes.map fun o => ⟨closed, sibling, o⟩)

/-! ## `wakeup_chain`: `Mcp::Tools::ScheduleWakeupTool#call` -/

structure WakeupChainInput where
  /-- `AppSetting#wakeup_chain_limit`. -/
  limit : Nat
  /-- The `chain_depth` of the wakeup whose turn is scheduling; none for a
  human turn. -/
  source_depth : Option Nat
  /-- That wakeup already scheduled its follow-up. -/
  source_has_child : Bool
  deriving ToJson, FromJson

structure WakeupChainOutput where
  /-- The new wakeup's `chain_depth`, or none when the tool refuses. -/
  depth : Option Nat
  deriving ToJson, FromJson

def wakeupChainAnswer (i : WakeupChainInput) : WakeupChainOutput :=
  let origin := match i.source_depth with
    | none => WakeupChain.Origin.human
    | some d => .wakeup d i.source_has_child
  { depth := WakeupChain.schedule i.limit origin }

/-- Limits one to three; a human turn, and a wakeup at every depth up to one
past the limit (an operator can lower the limit under a running chain), with
and without its follow-up. -/
def wakeupChain : Model :=
  Model.ofFn "wakeup_chain" .fixture wakeupChainAnswer
    ([1, 2, 3].flatMap fun limit =>
      ⟨limit, none, false⟩ :: ((List.range (limit + 1)).flatMap fun k =>
        [false, true].map fun child => ⟨limit, some (k + 1), child⟩))

/-! ## `superseded_ci_repair`: `WorkUnits::Gates::CiRepairSafety.moot_block?` -/

/-- The gate's block kinds. -/
def ciRepairBlockTable : List (SupersededCiRepair.Block × String) :=
  [(.disabled, "ci_repair_disabled"), (.baseShaUnknown, "base_sha_unknown"), (.branchBehind, "branch_behind_base"),
   (.baseRepairActive, "base_repair_active"), (.baseNotKnownHealthy, "base_not_known_healthy"),
   (.duplicate, "duplicate_active_ci_repair")]
instance : ToJson SupersededCiRepair.Block := ⟨enumToJson ciRepairBlockTable⟩
instance : FromJson SupersededCiRepair.Block := ⟨enumFromJson "block kind" ciRepairBlockTable⟩

structure SupersededCiRepairInput where
  kind : SupersededCiRepair.Block
  /-- Main has moved past the repair's base. -/
  superseded : Bool
  deriving ToJson, FromJson

structure SupersededCiRepairOutput where
  /-- The repair can never run as dispatched and is cancelled. -/
  moot : Bool
  deriving ToJson, FromJson

def supersededCiRepair : Model :=
  Model.ofFn "superseded_ci_repair" .fixture
    (fun (i : SupersededCiRepairInput) =>
      ({ moot := SupersededCiRepair.mootBlock i.kind i.superseded } : SupersededCiRepairOutput))
    (SupersededCiRepair.blocks.flatMap fun b => [true, false].map fun s => ⟨b, s⟩)

/-! ## `invocation_binding`: `Permissions::LeaseAuthorizer` over an approve-once lease -/

structure InvocationBindingInput where
  /-- The lease was issued family-wide (no operation). -/
  family_wide : Bool
  /-- The call classifies to the lease's operation. -/
  same_operation : Bool
  /-- The call is to the tool the owner approved. -/
  same_tool : Bool
  /-- The call's `InvocationFingerprint` equals the lease's. -/
  fingerprint_equal : Bool
  /-- Every effect of the call is granted by the lease. -/
  effects_granted : Bool
  deriving ToJson, FromJson

structure InvocationBindingOutput where
  /-- The lease authorizes the call. -/
  admitted : Bool
  deriving ToJson, FromJson

def invocationBinding : Model :=
  Model.ofFn "invocation_binding" .fixture
    (fun (i : InvocationBindingInput) =>
      ({ admitted := InvocationBinding.admits
          ⟨i.family_wide, i.same_operation, i.same_tool, i.fingerprint_equal, i.effects_granted⟩ }
        : InvocationBindingOutput))
    (InvocationBinding.calls.map fun c =>
      ⟨c.familyWide, c.sameOperation, c.sameTool, c.fingerprintEqual, c.effectsGranted⟩)

/-- The gate decision models, in fixture order. -/
structure InvocationLivenessInput where
  surface : String
  expired : Bool
  terminal : Bool := false
  active : Bool := false
  turn_scoped : Bool := false
  recorded : Bool := false
  recorded_matches : Bool := false
  live : Bool := false
  fallback_matches : Bool := false
  deriving ToJson, FromJson

structure InvocationLivenessOutput where
  authorized : Bool
  deriving ToJson, FromJson

def invocationLiveness : Model :=
  Model.ofFn "invocation_liveness" .fixture
    (fun (i : InvocationLivenessInput) =>
      ({ authorized := if i.surface == "run" then
          InvocationLiveness.runAuthorizes ⟨i.expired, i.terminal, i.active⟩
        else InvocationLiveness.chatAuthorizes
          ⟨i.expired, i.turn_scoped, i.recorded, i.recorded_matches, i.live, i.fallback_matches⟩ }
        : InvocationLivenessOutput))
    ((InvocationLiveness.runInputs.map fun i =>
        ⟨"run", i.expired, i.terminal, i.active, false, false, false, false, false⟩) ++
      (InvocationLiveness.chatInputs.map fun i =>
        ⟨"chat", i.expired, false, false, i.turnScoped, i.recorded, i.recordedMatches,
          i.live, i.fallbackMatches⟩))

structure RuntimeRelayCallLivenessInput where
  name : String
  liveness : String
  deadline_ms : Nat
  terminal_at_ms : Option Nat
  disconnect_at_ms : Option Nat
  deriving ToJson, FromJson

structure RuntimeRelayCallLivenessOutput where
  outcome : String
  returned_by_ms : Nat
  deriving ToJson, FromJson

def runtimeRelayCallLivenessAnswer (i : RuntimeRelayCallLivenessInput) :
    RuntimeRelayCallLivenessOutput :=
  let liveness := if i.liveness == "live" then
      RuntimeRelayCallLiveness.Liveness.live
    else RuntimeRelayCallLiveness.Liveness.dead
  let bound := i.deadline_ms + 250
  let terminal := i.terminal_at_ms.map fun observedAt =>
    RuntimeRelayCallLiveness.Observation.terminalRow observedAt true
  let disconnected := i.disconnect_at_ms.map fun observedAt =>
    RuntimeRelayCallLiveness.Observation.daemonDisconnected observedAt
  let schedule := terminal.toList ++ disconnected.toList ++
    [RuntimeRelayCallLiveness.Observation.awaitPoll bound]
  let state := RuntimeRelayCallLiveness.run
    (RuntimeRelayCallLiveness.call i.deadline_ms liveness) schedule
  { outcome := match state.outcome with
      | .waiting => "waiting"
      | .result => "result"
      | .typedError => if liveness == .live then
          "RuntimeRelay::DeadlineExceeded"
        else "RuntimeRelay::Disconnected"
    returned_by_ms := if liveness == .live then bound else 0 }

def runtimeRelayCallLiveness : Model :=
  Model.ofFn "runtime_relay_call_liveness" .fixture runtimeRelayCallLivenessAnswer
    [ ⟨"worker never connected", "never_connected", 1000, none, none⟩,
      ⟨"worker disconnected before admission", "disconnected", 1000, none, none⟩,
      ⟨"connected worker never answers", "live", 1000, none, none⟩,
      ⟨"connected worker disappears while caller waits", "live", 1000, none, some 110⟩,
      ⟨"connected worker answers", "live", 1000, some 110, none⟩ ]

/-! ## Ordinary success dependencies on open Jobs outside a shared Epic -/

open Kernel.Deps in
def dependencyStates : List (Open × String) :=
  [(.implemented, "implemented"), (.approved, "approved"), (.landing, "landing"), (.elsewhere, "queued")]

instance : ToJson Kernel.Deps.Open := ⟨enumToJson dependencyStates⟩
instance : FromJson Kernel.Deps.Open := ⟨enumFromJson "parent state" dependencyStates⟩

structure DependencyInput where
  state : Kernel.Deps.Open
  same_repository : Bool
  pr_ready : Bool
  withdrawn : Bool
  deriving ToJson, FromJson

structure DependencyOutput where
  executable : Bool
  strict : Bool
  deriving ToJson

open Kernel.Deps in
def dependencyExecution : Model :=
  Model.ofFn "dependency_execution" .fixture
    (fun (i : DependencyInput) =>
      let parent : JobView := {
        closed := none, openState := i.state, sameRepository := i.same_repository,
        prReady := i.pr_ready, approvalWithdrawn := i.withdrawn, sameEpic := false,
        landedSha := false, stageReached := false }
      ({ executable := satisfiedAfter .success parent, strict := succeeded .success parent } : DependencyOutput))
    (dependencyStates.flatMap fun (state, _) =>
      bools.flatMap fun same => bools.flatMap fun ready => bools.map fun revoked =>
        ⟨state, same, ready, revoked⟩)

def gateModels : List Model := [approvalEffect, closedIntent, wakeupChain, supersededCiRepair, invocationBinding,
  invocationLiveness, runtimeRelayCallLiveness, dependencyExecution]

#guard gateModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard gateModels.map (·.fixtureInputs.length) == [16, 16, 21, 12, 32, 70, 5, 32]
-- A human turn starts a chain at depth 1; a wakeup at the limit is refused.
#guard (wakeupChain.answer (toJson ({ limit := 2, source_depth := none, source_has_child := false } : WakeupChainInput))).toOption ==
  some (toJson ({ depth := some 1 } : WakeupChainOutput))
#guard (wakeupChain.answer (toJson ({ limit := 2, source_depth := some 2, source_has_child := false } : WakeupChainInput))).toOption ==
  some (toJson ({ depth := none } : WakeupChainOutput))
-- A closed Job's intent ends with its last unit, whatever the cancel reason.
#guard (closedIntentAnswer ⟨true, false, .cancelRelaunch⟩).intent_ends
#guard !(closedIntentAnswer ⟨false, false, .cancelRelaunch⟩).intent_ends

end Oracle
end SyrusModel
