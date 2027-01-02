/-!
# A loosening change never becomes current without an approval

A monitor's checks live in immutable versions. `RuleService#update_monitor`
diffs the new definition with the monitor's current one (`Diff`) and builds the
version with `approval_state_for(loosening)`: a loosening change is saved
`pending`, any other `not_required`. A version is made current only when
`MonitorVersion#usable_as_current?` holds, which is true for `not_required` and
`approved` and false for `pending` and `rejected`. `RuleService#decide` moves
a version only out of `pending`, to `approved` (which also makes it current)
or `rejected`; deciding any other version is refused and changes nothing.

A change loosens a check exactly when it carries one of seven classes
(`Diff::LOOSENING_KINDS`): an assertion removed, a step removed, a deadline
widened, a latency budget widened, an assertion relaxed, a step or monitor
disabled, or a disable expiry extended. The model takes the classes as given: which concrete edits
produce each kind (a lower minimum, a longer timeout) is `Diff`'s business and
is checked by the rule-service specs; this model is about what the rule
service does with the answer.

The editor controllers add no approval transition of their own. The save and
step-control endpoints delegate to `RuleService#update_monitor` or
`#set_step_enabled`, and the version endpoints delegate to `#approve` or
`#reject`. `uiFinalState` and `uiIsCurrent` model that controller path, while
`ui_path_matches_rule_service` and `ui_loosening_needs_approval` prove that it
has exactly the rule-service result and preserves the same approval barrier.
The controller conformance examples replay every generated fixture through
those HTTP endpoints, establishing the delegation premise against Ruby.

Proved for every change and every sequence of decisions: a loosening change
produces a current version only when some decision approved it
(`loosening_needs_approval`); with no decision it never becomes current
(`loosening_not_current_without_decision`); a rejection before any approval
leaves it never current (`rejection_is_final`); and a change that loosens
nothing is current at once (`plain_change_is_current`) and cannot be made
anything else by a later decision (`plain_change_stays_current`).
-/

namespace MonitorsModel
namespace LooseningApproval

/-- The seven loosening classes a change can carry (`Diff::LOOSENING_KINDS`). -/
structure Change where
  assertionRemoved : Bool
  stepRemoved : Bool
  deadlineWidened : Bool
  latencyWidened : Bool
  assertionRelaxed : Bool
  disabled : Bool
  disableExtended : Bool
  deriving DecidableEq, Repr

/-- `Diff::Result#loosening?`: some change is one of the loosening kinds. -/
def loosening (c : Change) : Bool :=
  c.assertionRemoved || c.stepRemoved || c.deadlineWidened || c.latencyWidened
    || c.assertionRelaxed || c.disabled || c.disableExtended

/-- A disable can target a single step or the whole monitor. The distinction
matters because malformed text expiry is a StepState branch, while monitor
expiry is stored as a typed database time and cannot be malformed. -/
inductive DisableTarget where
  | step | monitor
  deriving DecidableEq, Repr

/-- `MonitorVersion#approval_state`. -/
inductive Approval where
  | notRequired | pending | approved | rejected
  deriving DecidableEq, Repr

/-- `RuleService#approval_state_for`. -/
def initialState (loosening : Bool) : Approval :=
  if loosening then .pending else .notRequired

/-- `MonitorVersion#usable_as_current?`: what a monitor may point at. -/
def usableAsCurrent : Approval → Bool
  | .notRequired => true
  | .approved => true
  | .pending => false
  | .rejected => false

/-- `RuleService#decide` for an otherwise valid proposal. The expiry flag is
`MonitorVersion#disable_expired?` at decision time, including equality with
the deadline. An expired step or monitor disable can still be rejected. -/
def decideAtExpiry (s : Approval) (approve expired : Bool) : Approval :=
  match s with
  | .pending => if approve then (if expired then .pending else .approved) else .rejected
  | other => other

theorem expired_disable_remains_rejectable :
    decideAtExpiry .pending true true = .pending ∧
    decideAtExpiry .pending false true = .rejected := by decide

/-- The decision sequences below assume no disable deadline has elapsed. -/
def decide (s : Approval) (approve : Bool) : Approval :=
  decideAtExpiry s approve false

/-- The version's approval state after a sequence of decisions. -/
def finalState (c : Change) (decisions : List Bool) : Approval :=
  decisions.foldl decide (initialState (loosening c))

/-- Whether the monitor's current version is this one: it was made current when
saved (not required) or when approved. -/
def isCurrent (c : Change) (decisions : List Bool) : Bool :=
  usableAsCurrent (finalState c decisions)

/-- The editor-controller path after its request parsing succeeds. The
controllers delegate saving and decisions to the same rule-service operations,
so the path has no additional approval-state transition. -/
def uiFinalState (c : Change) (decisions : List Bool) : Approval :=
  finalState c decisions

/-- Whether the version submitted through the editor-controller path is
current after the operator decisions submitted through its version endpoints. -/
def uiIsCurrent (c : Change) (decisions : List Bool) : Bool :=
  usableAsCurrent (uiFinalState c decisions)

/-- The UI path and direct rule-service path produce the same approval state
and current-version decision for every change and decision sequence. -/
theorem ui_path_matches_rule_service (c : Change) (ds : List Bool) :
    uiFinalState c ds = finalState c ds ∧ uiIsCurrent c ds = isCurrent c ds := by
  constructor <;> rfl

theorem rejected_stays_rejected (ds : List Bool) :
    ds.foldl decide .rejected = .rejected := by
  induction ds with
  | nil => rfl
  | cons d rest ih => simpa [List.foldl, decide, decideAtExpiry] using ih

/-- Starting pending, the version is usable only if some decision approved. -/
theorem pending_usable_needs_approval (ds : List Bool)
    (h : usableAsCurrent (ds.foldl decide .pending) = true) : true ∈ ds := by
  induction ds with
  | nil => simp [usableAsCurrent] at h
  | cons d rest ih =>
    cases d with
    | true => simp
    | false =>
      have : (false :: rest).foldl decide .pending = .rejected := by
        simpa [List.foldl, decide, decideAtExpiry] using rejected_stays_rejected rest
      simp [this, usableAsCurrent] at h

/-- No current version is ever produced from a loosening change without an
approval. -/
theorem loosening_needs_approval (c : Change) (ds : List Bool)
    (hl : loosening c = true) (hc : isCurrent c ds = true) : true ∈ ds := by
  unfold isCurrent finalState initialState at hc
  simp [hl] at hc
  exact pending_usable_needs_approval ds hc

/-- A loosening edit submitted through the UI controller path cannot become
current unless an operator decision approved it. -/
theorem ui_loosening_needs_approval (c : Change) (ds : List Bool)
    (hl : loosening c = true) (hc : uiIsCurrent c ds = true) : true ∈ ds := by
  exact loosening_needs_approval c ds hl hc

/-- With no decision at all, a loosening change is not current. -/
theorem loosening_not_current_without_decision (c : Change) (hl : loosening c = true) :
    isCurrent c [] = false := by
  simp [isCurrent, finalState, initialState, hl, usableAsCurrent]

/-- A rejection ahead of any approval is final. -/
theorem rejection_is_final (c : Change) (ds : List Bool) (hl : loosening c = true) :
    isCurrent c (false :: ds) = false := by
  simp [isCurrent, finalState, initialState, hl, List.foldl, decide, decideAtExpiry]
  simp [rejected_stays_rejected, usableAsCurrent]

/-- Approving a loosening change makes it current. -/
theorem approval_makes_current (c : Change) (hl : loosening c = true) :
    isCurrent c [true] = true := by
  simp [isCurrent, finalState, initialState, hl, List.foldl, decide, decideAtExpiry, usableAsCurrent]

/-- A change that loosens nothing is current as soon as it is saved. -/
theorem plain_change_is_current (c : Change) (hn : loosening c = false) :
    isCurrent c [] = true := by
  simp [isCurrent, finalState, initialState, hn, usableAsCurrent]

/-- Deciding a version that needed no approval changes nothing. -/
theorem plain_change_stays_current (c : Change) (ds : List Bool) (hn : loosening c = false) :
    isCurrent c ds = true := by
  have key : ∀ (l : List Bool), l.foldl decide .notRequired = .notRequired := by
    intro l
    induction l with
    | nil => rfl
    | cons d rest ih => simpa [List.foldl, decide, decideAtExpiry] using ih
  simp [isCurrent, finalState, initialState, hn, key, usableAsCurrent]

/-- Each of the seven classes alone makes a change loosening. -/
theorem each_kind_loosens (c : Change) :
    (c.assertionRemoved = true ∨ c.stepRemoved = true ∨ c.deadlineWidened = true
      ∨ c.latencyWidened = true ∨ c.assertionRelaxed = true
      ∨ c.disabled = true ∨ c.disableExtended = true) → loosening c = true := by
  intro h
  rcases h with h | h | h | h | h | h | h <;> simp [loosening, h]

/-- Neither a step nor a whole monitor can become disabled through the current
rule-service path unless its pending change is approved. -/
def disableChange (extended : Bool) : Change :=
  { assertionRemoved := false, stepRemoved := false, deadlineWidened := false,
    latencyWidened := false, assertionRelaxed := false,
    disabled := !extended, disableExtended := extended }

theorem disable_needs_approval (target : DisableTarget) (extended : Bool) (ds : List Bool)
    (hc : isCurrent (disableChange extended) ds = true) : true ∈ ds := by
  have hl : loosening (disableChange extended) = true := by
    cases extended <;> decide
  cases target <;> exact loosening_needs_approval (disableChange extended) ds hl hc

/-- The states read by `StepState.enabled?` and `Monitor#enabled?`. `invalid`
is reachable only for a step loaded from malformed legacy definition data;
DefinitionValidator rejects it on every current write path. -/
inductive DisableState where
  | enabled
  | permanent
  | beforeExpiry
  | afterExpiry
  | invalid
  deriving DecidableEq, Repr

/-- `StepState.enabled?`, including its initial enabled guard, nil-expiry
branch, time comparison, and `ArgumentError` rescue. -/
def stepEnabled : DisableState → Bool
  | .enabled => true
  | .permanent => false
  | .beforeExpiry => false
  | .afterExpiry => true
  | .invalid => false

/-- `Monitor#enabled?`, including permanent and expiring disables. The
`invalid` case is enabled because it is unrepresentable for the typed database
column and is rejected before persistence; this makes the abstraction explicit
rather than silently treating it as a Ruby monitor state. -/
def monitorEnabled : DisableState → Bool
  | .enabled => true
  | .permanent => false
  | .beforeExpiry => false
  | .afterExpiry => true
  | .invalid => true

def enabledForTarget : DisableTarget → DisableState → Bool
  | .step => stepEnabled
  | .monitor => monitorEnabled

/-- The state-changing portion of `RuleService#set_step_enabled`,
`#set_monitor_enabled`, and `#decide`: until approval, a disable request leaves
the target enabled; approval applies the requested disabled state. Re-enabling
is represented by requesting `.enabled` and does not use this barrier. -/
def applyDisable (approved : Bool) (requested : DisableState) : DisableState :=
  if approved then requested else .enabled

/-- If either target is disabled after a disable request, approval occurred. -/
theorem effective_disable_needs_approval (target : DisableTarget)
    (requested : DisableState) (approved : Bool)
    (hd : enabledForTarget target (applyDisable approved requested) = false) :
    approved = true := by
  cases target <;> cases approved <;>
    simp [applyDisable, enabledForTarget, stepEnabled, monitorEnabled] at hd ⊢

/-- Both effective-state readers re-enable a temporary disable after expiry. -/
theorem approved_disable_ends_at_expiry (target : DisableTarget) :
    enabledForTarget target (applyDisable true .afterExpiry) = true := by
  cases target <;> decide

/-- Pre-fix counterexample: an expiring disable was classified as plain and
therefore became current without any approval. -/
def preFixExpiringDisable : Change :=
  { assertionRemoved := false, stepRemoved := false, deadlineWidened := false,
    latencyWidened := false, assertionRelaxed := false, disabled := false,
    disableExtended := false }

/-- The old classifier admitted an expiring disable immediately. -/
theorem pre_fix_expiring_disable_counterexample :
    isCurrent preFixExpiringDisable [] = true := by decide

end LooseningApproval
end MonitorsModel
