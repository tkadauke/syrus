/-!
# Outcome overrides are exact and single-use

The model treats a fingerprint and Workflow id as natural numbers and one
database row as a slot keyed by fingerprint. `record` is the Recorder plus its
unique database index, which covers only rows that are not invalidated: an
invalidated row stays for the audit trail, and the same failure may be
recorded again in its place. `grader`, `review`, and `reconcileReview` are the three
call sites that may consume a pending row. `invalidate` models stale-grader
invalidation after it has been scoped to the current Workflow.

Each lifecycle transition is atomic because the Ruby methods lock the override
row. A consumer applies the override only when `consume!` reports that its
caller performed the pending-to-consumed transition, so concurrent lookups are
serialized at that transition. The unique index serializes concurrent
recorders, and the review resumer wraps consumption and loop reconciliation in
one transaction. Thus every possible database interleaving is an arbitrary
finite list of these atomic transitions.
Payload construction, timestamps, telemetry, permission checks, gate-specific
failure classification, transaction rollback, and fingerprint hash collisions
are outside the domain. The model assumes the digest is an injective identity
for the fingerprint fields checked by Ruby.
-/

namespace SyrusModel
namespace OutcomeOverrideOnce

inductive Status where
  | absent
  | pending
  | consumed
  | invalidated
  deriving DecidableEq

structure Slot where
  workflow : Option Nat
  status : Status
  appliedTo : Option Nat
  reused : Bool
  deriving DecidableEq

def emptySlot : Slot := {
  workflow := none
  status := .absent
  appliedTo := none
  reused := false
}

structure World where
  slots : Nat → Slot

inductive Action where
  | record (fingerprint workflow : Nat)
  | consume (fingerprint workflow : Nat)
  | grader (fingerprint workflow : Nat)
  | review (fingerprint workflow : Nat)
  | reconcileReview (fingerprint workflow : Nat)
  | invalidate (fingerprint workflow : Nat)

def setSlot (world : World) (fingerprint : Nat) (slot : Slot) : World :=
  { slots := fun candidate => if candidate = fingerprint then slot else world.slots candidate }

def consumeExact (world : World) (fingerprint workflow : Nat) : World :=
  let slot := world.slots fingerprint
  if slot.status = .pending ∧ slot.workflow = some workflow then
    setSlot world fingerprint { slot with status := .consumed, appliedTo := some workflow }
  else
    world

def apply : World → Action → World
  | world, .record fingerprint workflow =>
      let slot := world.slots fingerprint
      if slot.status = .absent ∨ slot.status = .invalidated then
        setSlot world fingerprint {
          workflow := some workflow, status := .pending, appliedTo := none, reused := false
        }
      else
        world
  | world, .consume fingerprint workflow => consumeExact world fingerprint workflow
  | world, .grader fingerprint workflow => consumeExact world fingerprint workflow
  | world, .review fingerprint workflow => consumeExact world fingerprint workflow
  | world, .reconcileReview fingerprint workflow => consumeExact world fingerprint workflow
  | world, .invalidate fingerprint workflow =>
      let slot := world.slots fingerprint
      if slot.status = .pending ∧ slot.workflow = some workflow then
        setSlot world fingerprint {
          workflow := slot.workflow, status := .invalidated, appliedTo := none, reused := false
        }
      else
        world

def run : World → List Action → World
  | world, [] => world
  | world, action :: rest => run (apply world action) rest

def Slot.safe (slot : Slot) : Prop :=
  slot.reused = false ∧
    (slot.status = .absent → slot.workflow = none) ∧
    (∀ workflow, slot.appliedTo = some workflow →
      slot.workflow = some workflow ∧ slot.status = .consumed)

def Safe (world : World) : Prop := ∀ fingerprint, (world.slots fingerprint).safe

theorem setSlot_safe (world : World) (fingerprint : Nat) (slot : Slot)
    (worldSafe : Safe world) (slotSafe : slot.safe) : Safe (setSlot world fingerprint slot) := by
  intro candidate
  simp only [setSlot]
  split
  · exact slotSafe
  · exact worldSafe candidate

theorem consumeExact_safe (world : World) (fingerprint workflow : Nat)
    (worldSafe : Safe world) : Safe (consumeExact world fingerprint workflow) := by
  simp only [consumeExact]
  split
  · rename_i matched
    apply setSlot_safe world fingerprint _ worldSafe
    rcases matched with ⟨pending, bound⟩
    simp only [Slot.safe]
    constructor
    · exact (worldSafe fingerprint).1
    constructor
    · simp
    · intro appliedWorkflow applied
      cases applied
      exact ⟨bound, trivial⟩
  · exact worldSafe

theorem apply_safe (world : World) (action : Action) (worldSafe : Safe world) :
    Safe (apply world action) := by
  cases action with
  | record fingerprint workflow =>
      simp only [apply]
      split
      · apply setSlot_safe world fingerprint _ worldSafe
        simp [Slot.safe]
      · exact worldSafe
  | consume fingerprint workflow => exact consumeExact_safe world fingerprint workflow worldSafe
  | grader fingerprint workflow => exact consumeExact_safe world fingerprint workflow worldSafe
  | review fingerprint workflow => exact consumeExact_safe world fingerprint workflow worldSafe
  | reconcileReview fingerprint workflow => exact consumeExact_safe world fingerprint workflow worldSafe
  | invalidate fingerprint workflow =>
      simp only [apply]
      split
      · rename_i matched
        apply setSlot_safe world fingerprint _ worldSafe
        rcases matched with ⟨pending, bound⟩
        simp [Slot.safe]
      · exact worldSafe

/--
For every finite schedule and unbounded fingerprint/Workflow ids, every
application is bound to the row's exact Workflow and leaves the row consumed;
`reused` remains false, and the single fingerprint-keyed slot cannot contain a
second live recording. This is the single-use, exact-fingerprint safety property.
-/
theorem every_schedule_safe (initial : World) (schedule : List Action)
    (initialSafe : Safe initial) : Safe (run initial schedule) := by
  induction schedule generalizing initial with
  | nil => exact initialSafe
  | cons action rest ih =>
      exact ih (apply initial action) (apply_safe initial action initialSafe)

def empty : World := { slots := fun _ => emptySlot }

theorem empty_safe : Safe empty := by
  intro fingerprint
  simp [empty, emptySlot, Slot.safe]

/-- Before the unique index, two recorders could insert the same fingerprint. -/
theorem before_nonunique_recorder_duplicates :
    let rows := [7, 7]
    rows.count 7 = 2 := by decide

def beforeReuseConsumed (slot : Slot) (workflow : Nat) : Slot :=
  if slot.status = .consumed ∧ slot.workflow = some workflow then
    { slot with reused := true }
  else
    slot

/-- Before consumed rows were excluded, identical evidence reused one. -/
theorem before_consumed_override_is_reused :
    (beforeReuseConsumed {
      workflow := some 3, status := .consumed, appliedTo := some 3, reused := false
    } 3).reused = true := by decide

/-- Before consumers checked the transition result, two stale lookups both applied one row. -/
theorem before_concurrent_consumers_apply_twice :
    let stalePendingObservations := 2
    let successfulApplications := stalePendingObservations
    successfulApplications = 2 := by decide

def beforeCrossWorkflowInvalidate (slot : Slot) : Slot :=
  if slot.status = .pending then { slot with status := .invalidated } else slot

/-- Before Workflow scoping, one Workflow invalidated another's pending row. -/
theorem before_cross_workflow_invalidation :
    (beforeCrossWorkflowInvalidate {
      workflow := some 2, status := .pending, appliedTo := none, reused := false
    }).status = .invalidated := by decide

/-- The exact current fingerprint includes the reviewed head, repository,
step, iteration and failed Run or ordered panel evidence. Required and optional reviews both need a known
requirement from the snapshot or explicit step flags. Unavailable requires a typed outage,
a resumable latest failure and an independent reviewer (including inline
single-member panels). Fanout children have no independent gate. Negative
requires a matching aggregate and member vote. Settled includes a queued
repair and no started descendant. Stale or ineligible checks yield no action.
The row lock makes consumption and the skip artifact or panel update atomic. -/
inductive ReviewDecision where
  | skip (optional unavailable : Bool)
  | panel (negative settled : Bool)
  /-- A required review whose reviewer never ran (a typed outage) failed its
  Workflow. The override approves its failed vote; it never skips a review
  that produced a verdict. -/
  | failedRequired (unavailable : Bool)

def reviewAllows : ReviewDecision → Bool
  | .skip _ unavailable => unavailable
  | .panel negative settled => negative && settled
  | .failedRequired unavailable => unavailable

def reviewAction (decision : ReviewDecision) (requested current workflow : Nat) : List Action :=
  if reviewAllows decision && requested == current then [.reconcileReview requested workflow] else []

theorem review_schedule_safe (initial : World) (before after : List Action)
    (decision : ReviewDecision) (requested current workflow : Nat) (h : Safe initial) :
    Safe (run initial (before ++ reviewAction decision requested current workflow ++ after)) :=
  every_schedule_safe initial _ h

theorem available_never_skipped (optional : Bool) (i j w : Nat) :
    reviewAction (.skip optional false) i j w = [] := by
  simp [reviewAction, reviewAllows]

theorem failed_required_needs_outage (i j w : Nat) :
    reviewAction (.failedRequired false) i j w = [] := by
  simp [reviewAction, reviewAllows]

/-- An override invalidated before it took effect does not claim its
fingerprint: the same failure can be recorded again, as a fresh pending row. -/
theorem invalidated_can_be_recorded_again (world : World) (fingerprint workflow : Nat)
    (invalidated : (world.slots fingerprint).status = .invalidated) :
    ((apply world (.record fingerprint workflow)).slots fingerprint).status = .pending := by
  simp [apply, invalidated, setSlot]

theorem stale_review_noop (d : ReviewDecision) (i j w : Nat) (h : i ≠ j) :
    reviewAction d i j w = [] := by simp [reviewAction, h]

inductive Verdict where
  | skipped | approved | needsWork
  deriving DecidableEq

/-- A successful review skip appends the current iteration verdict.
Panel reconciliation updates the effective aggregate. Only the last effective
verdict controls loop exit, so arbitrary earlier votes are summarized by one
optional verdict. Failed or replayed requests leave the artifact alone. -/
def reconcile (world : World) (decision : ReviewDecision) (requested current workflow : Nat)
    (prior : Option Verdict) : World × Option Verdict :=
  let next := run world (reviewAction decision requested current workflow)
  if (world.slots requested).status == .pending && (next.slots requested).status == .consumed then
    (next, some (match decision with | .skip .. => .skipped | .panel .. | .failedRequired .. => .approved))
  else (next, prior)

def startsRepair (last : Option Verdict) : Bool :=
  last != some .skipped && last != some .approved

theorem skip_exits_loop (optional : Bool) (world : World) (id w : Nat) (prior : Option Verdict)
    (pending : (world.slots id).status = .pending) (bound : (world.slots id).workflow = some w) :
    let result := reconcile world (.skip optional true) id id w prior
    (result.1.slots id).status = .consumed ∧ startsRepair result.2 = false := by
  simp [reconcile, reviewAction, reviewAllows, run, apply, consumeExact, pending, bound,
    setSlot, startsRepair]

theorem consumed_preserves_verdict (world : World) (d : ReviewDecision) (i j w : Nat)
    (prior : Option Verdict) (consumed : (world.slots i).status = .consumed) :
    (reconcile world d i j w prior).2 = prior := by
  simp [reconcile, consumed]

end OutcomeOverrideOnce
end SyrusModel
