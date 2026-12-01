/-!
# One owner for every stale intent wait (F190)

A WorkIntent can sit in `waiting` after the gate that parked it has passed. Two
reconciler checks claim such a wait:

* `waiting_work_intent_ready_for_recheck` (repair `recheck_waiting_work_intent`,
  `WorkIntents::Scheduler.evaluate!`): re-runs the gates and requests the
  intent again, but only clears a wait whose reason a gate manages.
* `waiting_work_intent_with_active_unit` (repair
  `clear_waiting_work_intent_active_unit`): requests the intent again when a
  WorkUnit for it is already active, whatever the wait reason.

Both read "waiting and every gate passes"; only the second asked for an active
unit. So an intent with an active unit was flagged twice in one pass, and
whichever repair ran second was skipped as "not waiting" (production, twice in
sixteen hours). F190 makes the recheck leave such an intent to the active-unit
repair.

This file proves, over every combination of the inputs both checks read:

1. `before_double`: before the fix, a stale wait with an active unit was
   claimed by both checks.
2. `after_exclusive`: no intent is claimed by both.
3. `after_complete`: every stale wait (waiting, gates pass) is claimed by one.
4. `recheck_agrees` / `clear_agrees`: each repair acts on every intent its
   classifier claims whose wait it can clear (the executors re-check with the
   same predicates; `managed` is the recheck's own limit).
-/

namespace SyrusModel
namespace IntentWaitExclusive

/-- What the two checks and their repairs read about an intent. -/
structure Intent where
  waiting : Bool      -- `intent.waiting?`
  gatesPass : Bool    -- `intent_gates_pass?`
  activeUnit : Bool   -- `active_work_unit_ids_for_intent(intent).any?`
  managed : Bool      -- the wait reason is one a gate manages (`managed_wait_reason?`)
  deriving DecidableEq, Repr

def all : List Intent := Id.run do
  let bools := [true, false]
  let mut out := []
  for a in bools do
    for b in bools do
      for c in bools do
        for d in bools do
          out := out ++ [⟨a, b, c, d⟩]
  return out

/-- A wait nothing justifies any more. -/
def stale (i : Intent) : Bool := i.waiting && i.gatesPass

/-- `classify_waiting_work_intents_ready_for_recheck` before F190. -/
def recheckBefore (i : Intent) : Bool := i.waiting && i.gatesPass

/-- After F190: an intent with an active unit is the other check's. -/
def recheckAfter (i : Intent) : Bool := i.waiting && i.gatesPass && !i.activeUnit

/-- `classify_waiting_work_intents_with_active_units` (unchanged). -/
def withActiveUnit (i : Intent) : Bool := i.waiting && i.activeUnit && i.gatesPass

/-- The production case: a stale wait whose intent already has an active unit. -/
def doubled : Intent := ⟨true, true, true, true⟩

theorem before_double : recheckBefore doubled = true ∧ withActiveUnit doubled = true := by decide

theorem after_exclusive : all.all (fun i => !(recheckAfter i && withActiveUnit i)) = true := by decide

theorem after_complete : all.all (fun i => !stale i || recheckAfter i || withActiveUnit i) = true := by decide

/-- `RecheckWaitingWorkIntent#perform`: waiting, gates pass (`evaluate!` returns
pass); it clears the wait when the reason is managed. -/
def recheckClears (i : Intent) : Bool := i.waiting && i.gatesPass && i.managed

/-- `ClearWaitingWorkIntentActiveUnit#perform`: waiting, an active unit, gates
pass; it requests the intent whatever the reason. -/
def clearClears (i : Intent) : Bool := i.waiting && i.activeUnit && i.gatesPass

theorem recheck_agrees : all.all (fun i => !(recheckAfter i && i.managed) || recheckClears i) = true := by decide

theorem clear_agrees : all.all (fun i => !withActiveUnit i || clearClears i) = true := by decide

end IntentWaitExclusive
end SyrusModel
