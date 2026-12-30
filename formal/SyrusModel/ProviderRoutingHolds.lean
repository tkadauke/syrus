/-!
# Provider-routing holds remain unique, bounded, and release-monotone

`ProviderRouting::HoldAdmission#apply!` serializes lookup/write with the
Workflow row lock and the generated `active_workflow_id` unique index.  A
uniqueness conflict is retried once and then raised.  `HoldReevaluator#call`
selects outside the transaction, then locks and rechecks the selected hold
before `HoldAdmission` may update it.  `HoldRelease.call` locks the same
Workflow and hold before changing its status.

This model fixes one Workflow and admits any number of admission and
reevaluation actors.  `Action` schedules their individual boundaries in any
finite order.  Database transactions are represented by the atomic `admit`,
`release`, and `reevaluateWrite` transitions; selection remains separately
interleavable because Ruby performs it before taking those locks.  The
database unique index is represented by `active : Option Nat`.  Hold ids are
monotone, and `released` remembers row identities, not routing-rule ids.

Proved for every finite schedule:

* there is at most one active hold for the Workflow (`one_active`);
* two uniqueness conflicts leave an admission terminal, so it performs at
  most two writes (`two_conflicts_terminate`, `admission_attempts_bounded`);
* a reevaluator whose selected hold is no longer active is a no-op, including
  after a release and after any legitimate replacement admission
  (`stale_reevaluation_noop`, `release_sticks_against_selected_reevaluation`).

The old reevaluator, which admitted from its stale selection without
rechecking, has the concrete release/replacement counterexample
`before_release_replaced_by_stale_reevaluation`.
-/

namespace SyrusModel
namespace ProviderRoutingHolds

inductive Admission where
  | first | retry | admitted | failed
  deriving DecidableEq, Repr

structure State where
  /-- The generated unique key permits zero or one active row per Workflow. -/
  active : Option Nat
  nextId : Nat
  released : List Nat
  admissions : Nat → Admission
  /-- Hold id observed by a reevaluator before it enters the transaction. -/
  selections : Nat → Option Nat

inductive Action where
  | admitSuccess (actor : Nat)
  | admitConflict (actor : Nat)
  | release
  | reevaluateSelect (actor : Nat)
  | reevaluateWrite (actor : Nat) (stillHeld : Bool)
  deriving DecidableEq, Repr

def setAdmission (s : State) (actor : Nat) (value : Admission) : State :=
  { s with admissions := fun i => if i = actor then value else s.admissions i }

def setSelection (s : State) (actor : Nat) (value : Option Nat) : State :=
  { s with selections := fun i => if i = actor then value else s.selections i }

/-- The locked lookup/write.  An existing active row is updated; otherwise a
    new identity is inserted.  Thus a later admission after release is a new
    row, never a resurrection. -/
def admit (s : State) : State :=
  match s.active with
  | some _ => s
  | none => { s with active := some s.nextId, nextId := s.nextId + 1 }

def release (s : State) : State :=
  match s.active with
  | none => s
  | some id => { s with active := none, released := id :: s.released }

/-- The fixed locked recheck: only the row that is still active can be
    updated.  A held decision updates it in place; a cleared decision clears
    it. -/
def reevaluateWrite (s : State) (actor : Nat) (stillHeld : Bool) : State :=
  match s.selections actor with
  | some id =>
      if s.active = some id then
        if stillHeld then s else { s with active := none }
      else s
  | none => s

def step (s : State) : Action → State
  | .admitSuccess actor =>
      match s.admissions actor with
      | .first | .retry => setAdmission (admit s) actor .admitted
      | _ => s
  | .admitConflict actor =>
      match s.admissions actor with
      | .first => setAdmission s actor .retry
      | .retry => setAdmission s actor .failed
      | _ => s
  | .release => release s
  | .reevaluateSelect actor => setSelection s actor s.active
  | .reevaluateWrite actor held => reevaluateWrite s actor held

def run : State → List Action → State
  | s, [] => s
  | s, action :: rest => run (step s action) rest

def initial : State := ⟨none, 0, [], fun _ => .first, fun _ => none⟩

/-- Released identities were allocated, and the active identity was allocated
    but has never been released. -/
def Safe (s : State) : Prop :=
  (∀ id, id ∈ s.released → id < s.nextId) ∧
    ∀ id, s.active = some id → id < s.nextId ∧ id ∉ s.released

theorem initial_safe : Safe initial := by
  simp [Safe, initial]

theorem admit_safe (s : State) (h : Safe s) : Safe (admit s) := by
  cases he : s.active with
  | some id => simpa [admit, he] using h
  | none =>
      rcases h with ⟨hr, ha⟩
      simp only [admit, he, Safe]
      constructor
      · intro id hid
        exact Nat.lt_succ_of_lt (hr id hid)
      · intro id hid
        simp only [Option.some.injEq] at hid
        subst id
        constructor
        · exact Nat.lt_add_one _
        · intro hmem
          exact Nat.lt_irrefl _ (hr s.nextId hmem)

theorem release_safe (s : State) (h : Safe s) : Safe (release s) := by
  rcases h with ⟨hr, ha⟩
  cases he : s.active with
  | none => simpa [release, he, Safe] using And.intro hr ha
  | some id =>
      have hi := ha id he
      simp only [release, he, Safe]
      constructor
      · intro releasedId hmem
        simp only [release, he, List.mem_cons] at hmem
        rcases hmem with rfl | hmem
        · exact hi.1
        · exact hr releasedId hmem
      · simp [release, he]

theorem reevaluate_safe (s : State) (actor : Nat) (held : Bool) (h : Safe s) :
    Safe (reevaluateWrite s actor held) := by
  unfold reevaluateWrite
  cases hs : s.selections actor with
  | none => simpa using h
  | some id =>
      simp only
      by_cases ha : s.active = some id
      · cases held with
        | false => simp [ha, Safe]; exact h.1
        | true => simpa [ha] using h
      · simpa [ha] using h

theorem step_safe (s : State) (action : Action) (h : Safe s) : Safe (step s action) := by
  cases action with
  | admitSuccess actor =>
      cases hp : s.admissions actor <;> simp [step, hp, setAdmission, Safe] <;>
        first | exact h | exact admit_safe s h
  | admitConflict actor =>
      cases hp : s.admissions actor <;> simpa [step, hp, setAdmission, Safe] using h
  | release => exact release_safe s h
  | reevaluateSelect actor => simpa [step, setSelection, Safe] using h
  | reevaluateWrite actor held => exact reevaluate_safe s actor held h

theorem run_safe (s : State) (schedule : List Action) (h : Safe s) : Safe (run s schedule) := by
  induction schedule generalizing s with
  | nil => exact h
  | cons action rest ih => exact ih (step s action) (step_safe s action h)

/-- The `Option` encoding is the generated unique index: every reachable
    state contains at most one active hold. -/
theorem one_active (schedule : List Action) :
    (run initial schedule).active.toList.length ≤ 1 := by
  cases h : (run initial schedule).active <;> simp

/-- First conflict consumes the single retry; the next conflict terminates. -/
theorem two_conflicts_terminate (s : State) (actor : Nat)
    (h : s.admissions actor = .first) :
    (step (step s (.admitConflict actor)) (.admitConflict actor)).admissions actor = .failed := by
  simp [step, h, setAdmission]

def attemptAction (actor : Nat) (conflict : Bool) : Action :=
  if conflict then .admitConflict actor else .admitSuccess actor

/-- Whatever each database write answers, two scheduled attempts leave the
    invocation terminal: success stops immediately, while two conflicts raise. -/
theorem two_attempts_terminal (s : State) (actor : Nat) (firstConflict secondConflict : Bool)
    (h : s.admissions actor = .first) :
    let result := step (step s (attemptAction actor firstConflict))
      (attemptAction actor secondConflict)
    result.admissions actor = .admitted ∨ result.admissions actor = .failed := by
  cases firstConflict <;> cases secondConflict <;> simp [attemptAction, step, h, setAdmission]

def attemptsUsed : Admission → Nat
  | .first => 0
  | .retry => 1
  | .admitted | .failed => 2

theorem admission_attempts_bounded (s : State) (actor : Nat) :
    attemptsUsed (s.admissions actor) ≤ 2 := by
  cases s.admissions actor <;> decide

theorem released_monotone_step (s : State) (action : Action) (id : Nat)
    (h : id ∈ s.released) : id ∈ (step s action).released := by
  cases action with
  | admitSuccess actor =>
      cases hp : s.admissions actor <;>
        cases ha : s.active <;> simp [step, hp, setAdmission, admit, ha, h]
  | admitConflict actor =>
      cases hp : s.admissions actor <;> simp [step, hp, setAdmission, h]
  | release =>
      cases ha : s.active <;> simp [step, release, ha, h]
  | reevaluateSelect actor => simp [step, setSelection, h]
  | reevaluateWrite actor held =>
      simp only [step]
      unfold reevaluateWrite
      cases hs : s.selections actor with
      | none => simpa using h
      | some selected =>
          simp only
          by_cases ha : s.active = some selected
          · cases held <;> simp [ha, h]
          · simp [ha, h]

theorem released_monotone_run (s : State) (schedule : List Action) (id : Nat)
    (h : id ∈ s.released) : id ∈ (run s schedule).released := by
  induction schedule generalizing s with
  | nil => exact h
  | cons action rest ih => exact ih (step s action) (released_monotone_step s action id h)

/-- A released row identity is never active after any continuation. -/
theorem released_never_active (before after : List Action) (id : Nat)
    (h : id ∈ (run initial before).released) :
    (run (run initial before) after).active ≠ some id := by
  have hb := run_safe initial before initial_safe
  have ha := run_safe (run initial before) after hb
  intro active
  exact (ha.2 id active).2 (released_monotone_run _ after id h)

/-- A selected hold that is no longer active cannot mutate the state.  This
    quantifies over every state, including one where arbitrary interleavings
    admitted a legitimate replacement after the selection went stale. -/
theorem stale_reevaluation_noop (s : State) (actor : Nat) (held : Bool) (selected : Nat)
    (hselection : s.selections actor = some selected)
    (hstale : s.active ≠ some selected) :
    reevaluateWrite s actor held = s := by
  simp [reevaluateWrite, hselection, hstale]

/-- Releasing the selected hold makes its later reevaluation a no-op for every
    state, actor, and held/cleared decision. -/
theorem release_sticks_against_selected_reevaluation
    (s : State) (actor : Nat) (held : Bool) (selected : Nat)
    (hselection : s.selections actor = some selected)
    (hactive : s.active = some selected) :
    reevaluateWrite (release s) actor held = release s := by
  simp [release, hactive, reevaluateWrite, hselection]

/-- Before the locked active-status recheck, a stale held reevaluation called
    HoldAdmission.  If release removed the selected active row, that real Ruby
    path inserted the next identity rather than resurrecting the released row. -/
def oldReevaluateWrite (s : State) (actor : Nat) (stillHeld : Bool) : State :=
  match s.selections actor with
  | some _ => if stillHeld then admit s else { s with active := none }
  | none => s

def beforeRelease : State :=
  { initial with active := some 0, nextId := 1, selections := fun _ => some 0 }

theorem before_release_replaced_by_stale_reevaluation :
    (oldReevaluateWrite (release beforeRelease) 0 true).active = some 1 := by decide

/-- The locked snapshot includes the selected provider, account generation
and source Run in a single identity. Only a live, unchanged choice may run. -/
inductive RetryVariant where
  | alternate (different allowed closed : Bool)
  | budget (previous limit : Nat)
  | recheck (passed : Bool)

def variantAllows : RetryVariant → Bool
  | .alternate different allowed closed => different && allowed && closed
  | .budget previous limit => decide (0 < previous ∧ previous < limit ∧ limit ≤ 1000)
  | .recheck passed => passed

def budgetOffer (previous : Nat) : Option Nat :=
  let limit := min (previous * 2) 1000
  if variantAllows (.budget previous limit) then some limit else none

def startRetry (s : State) (offered locked : Nat) (ready configured : Bool)
    (v : RetryVariant) : Bool :=
  s.active.isNone && ready && configured && offered == locked && variantAllows v

theorem alternate_requires_route (s : State) (i j : Nat) (ready configured different allowed closed : Bool)
    (h : startRetry s i j ready configured (.alternate different allowed closed)) :
    s.active = none ∧ configured ∧ i = j ∧ different ∧ allowed ∧ closed := by
  simp [startRetry, variantAllows] at h
  exact ⟨h.1.1.1.1, h.1.1.2, h.1.2, h.2.1.1, h.2.1.2, h.2.2⟩

/-- Between planning and the locked switch, any admission, release or
    reevaluation may run. The selected provider must still be the routed
    alternate at claim time and the source must still own the failure. -/
theorem switch_after_run_safe (s : State) (schedule : List Action) (safe : Safe s)
    (planned routed : Nat) (current configured different allowed closed : Bool)
    (h : startRetry (run s schedule) planned routed current configured
      (.alternate different allowed closed)) :
    Safe (run s schedule) ∧ current ∧ (run s schedule).active = none ∧ configured ∧
      planned = routed ∧ different ∧ allowed ∧ closed := by
  refine ⟨run_safe s schedule safe, ?_, alternate_requires_route _ _ _ _ _ _ _ _ h⟩
  simp [startRetry] at h
  exact h.1.1.1.2

theorem budget_increases (old limit : Nat) (h : variantAllows (.budget old limit)) :
    old < limit ∧ limit ≤ 1000 := by
  simp [variantAllows] at h
  exact h.2

/-- One failed Run. A probe id is bound to its offered choice by the stored
details. Queue, dispatch, external completion, and locked retry are separate events.
Unrelated probes can complete in either order. The locked choice folds in
account generation, provider, model and budget. Ready covers authorization,
source, worker, remediation and ownership checks. Configuration includes the
live account and availability policy. The Step lineage lock followed by a
locking latest-Run read serializes registration and claim through commit.
The failed bit denotes this exact failed Workflow, Step and latest Run.
A competing retry removes that source even if its replacement fails again.
Queue authorization includes a valid preflight. Rejected requests and
transaction rollbacks leave state unchanged. External I/O holds no lock. -/
inductive ProbePhase where
  | queued | running | completed
  deriving DecidableEq

structure RetryState where
  routing : State
  latest : Option Nat
  choice : Nat
  phase : ProbePhase
  calls : Nat
  passed : Nat → Option Nat
  failed : Bool
  starts : Nat

inductive RetryEvent where
  | route (action : Action)
  | queue (probe choice : Nat) (authorized expired : Bool)
  | dispatch (probe : Nat)
  | competingRetry
  | finish (probe offered : Nat) (passed : Bool)
  | claim (probe locked : Nat) (ready configured : Bool)

def retryStep (s : RetryState) : RetryEvent → RetryState
  | .route action => { s with routing := step s.routing action }
  | .queue id choice authorized expired =>
    let reuse := s.latest.isSome && s.phase != .completed && s.choice == choice && !expired
    if s.failed && authorized && !reuse then
      { s with latest := some id, choice := choice, phase := .queued }
    else s
  | .dispatch id =>
    if s.latest == some id && s.phase == .queued then
      { s with phase := .running, calls := s.calls + 1 }
    else s
  | .competingRetry => { s with failed := false }
  | .finish id choice ok =>
    { s with phase := if s.latest == some id then .completed else s.phase
             passed := fun n => if n == id then (if ok then some choice else none) else s.passed n }
  | .claim id locked ready configured =>
    if s.latest == some id && startRetry s.routing ((s.passed id).getD locked) locked (s.failed && ready)
        configured (.recheck (s.passed id).isSome) then
      { s with failed := false, starts := s.starts + 1 }
    else s

def RetryState.valid (s : RetryState) : Prop :=
  s.starts ≤ 1 ∧ (s.failed = true → s.starts = 0)

theorem retry_preserves (s : RetryState) (e : RetryEvent) (h : s.valid) :
    (retryStep s e).valid := by
  cases e with
  | queue _ _ _ _ | dispatch _ => simp only [retryStep]; split <;> exact h
  | competingRetry => exact ⟨h.1, by simp [retryStep]⟩
  | claim id locked ready configured =>
    simp only [retryStep]
    split
    · rename_i gate
      simp [startRetry, variantAllows] at gate
      have zero := h.2 (by grind)
      simp [RetryState.valid, zero]
    · exact h
  | _ => exact h

theorem probe_once (events : List RetryEvent) (s : RetryState) (h : s.valid) :
    (events.foldl retryStep s).valid := by
  induction events generalizing s with
  | nil => exact h
  | cons e rest ih => exact ih _ (retry_preserves s e h)

theorem claim_requires_current_pass (s : RetryState) (id locked : Nat) (ready configured : Bool)
    (h : (retryStep s (.claim id locked ready configured)).starts ≠ s.starts) :
    s.latest = some id ∧ s.passed id = some locked ∧ s.routing.active = none := by
  simp only [retryStep] at h
  split at h
  · rename_i gate
    simp [startRetry, variantAllows] at gate
    cases hp : s.passed id <;> simp [hp] at gate <;> grind
  · contradiction

theorem superseded_claim_noop (s : RetryState) (id locked : Nat) (ready configured : Bool)
    (stale : s.latest ≠ some id) :
    retryStep s (.claim id locked ready configured) = s := by
  simp [retryStep, stale]

theorem coalesce_active (s : RetryState) (id : Nat) (present : s.latest.isSome)
    (active : s.phase ≠ .completed) :
    retryStep s (.queue id s.choice true false) = s := by
  simp [retryStep, present, active]

theorem stale_dispatch_noop (s : RetryState) (id : Nat) (stale : s.latest ≠ some id) :
    retryStep s (.dispatch id) = s := by
  simp [retryStep, stale]

theorem duplicate_dispatch_noop (s : RetryState) (id : Nat) :
    retryStep (retryStep s (.dispatch id)) (.dispatch id) = retryStep s (.dispatch id) := by
  simp only [retryStep]
  split <;> simp_all

theorem late_pass_noop (s : RetryState) (id locked : Nat) (ready configured : Bool)
    (gone : s.failed = false) :
    retryStep s (.claim id locked ready configured) = s ∧
      retryStep s (.queue id locked true false) = s := by
  simp [retryStep, startRetry, gone]

end ProviderRoutingHolds
end SyrusModel
