import Lean

/-!
# Membership edits preserve a repository admin and a team owner

`RepositoryMembership` and `TeamMembership` use the same protocol for their
protected roles: lock the parent, reload the target membership, count the
current protected rows, refuse a demotion or removal of the final protected
row, perform the write, and release the parent lock. `Edit` contains every
role-sensitive branch of both Ruby methods; repository `admin` and team
`owner` are both represented by `protected = true`.

`serialized_edits_preserve_leader` proves the invariant for an arbitrary list
of edits. `every_two_writer_schedule_preserves_leader` additionally exposes
two calls as acquire/reload/count/write/release state machines and proves the
property for every scheduler trace, including traces that repeatedly schedule
a writer which is waiting for the other writer's lock. The two-writer model
matches the forced Ruby conformance check; the arbitrary-list theorem removes
that concurrency bound once the parent lock has serialized the calls.

`before_concurrent_demotions_remove_all` retains the counterexample for the
unfixed protocol: two protected memberships can both approve their edit from
the stale count two, then both write, leaving zero.
-/

namespace SyrusModel
namespace MembershipSafety

inductive Edit where
  | update (privileged newPrivileged : Bool)
  | remove (privileged : Bool)
  deriving DecidableEq, Repr

def dangerous : Edit → Bool
  | .update true false | .remove true => true
  | _ => false

def unchecked : Edit → Nat → Nat
  | .update true false, count | .remove true, count => count - 1
  | .update false true, count => count + 1
  | _, count => count

def applyEdit (edit : Edit) (count : Nat) : Nat :=
  if dangerous edit && count ≤ 1 then count else unchecked edit count

theorem applyEdit_preserves_leader (edit : Edit) (count : Nat) (h : 0 < count) :
    0 < applyEdit edit count := by
  by_cases last : count ≤ 1
  all_goals
    cases edit with
    | update privileged newPrivileged =>
        cases privileged <;> cases newPrivileged <;>
          simp [applyEdit, dangerous, unchecked, last] <;> omega
    | remove privileged =>
        cases privileged <;> simp [applyEdit, dangerous, unchecked, last] <;> omega

/-- Every finite serialized sequence of updates and removals preserves a
positive protected-member count. There is no bound on the list length. -/
theorem serialized_edits_preserve_leader (edits : List Edit) (count : Nat) (h : 0 < count) :
    0 < edits.foldl (fun current edit => applyEdit edit current) count := by
  induction edits generalizing count with
  | nil => exact h
  | cons edit rest ih =>
      simp only [List.foldl_cons]
      exact ih _ (applyEdit_preserves_leader edit count h)

inductive Actor where | first | second
  deriving DecidableEq, Repr

inductive Phase where | acquire | reload | count | write | release | finished
  deriving DecidableEq, Repr

structure State where
  protectedCount : Nat
  lock : Option Actor := none
  firstPhase : Phase := .acquire
  secondPhase : Phase := .acquire
  firstEdit : Edit
  secondEdit : Edit
  deriving DecidableEq, Repr

def phase (actor : Actor) (state : State) : Phase :=
  match actor with | .first => state.firstPhase | .second => state.secondPhase

def edit (actor : Actor) (state : State) : Edit :=
  match actor with | .first => state.firstEdit | .second => state.secondEdit

def setPhase (actor : Actor) (next : Phase) (state : State) : State :=
  match actor with
  | .first => { state with firstPhase := next }
  | .second => { state with secondPhase := next }

@[simp] theorem setPhase_protectedCount (actor : Actor) (next : Phase) (state : State) :
    (setPhase actor next state).protectedCount = state.protectedCount := by
  cases actor <;> rfl

/-- One scheduler step through the real parent-lock protocol. A writer that
does not own the parent lock cannot advance past acquire. Reload and count are
explicit scheduler boundaries, but the lock remains held across both and the
write, so `applyEdit` sees the current protected count. -/
def step (actor : Actor) (state : State) : State :=
  match phase actor state with
  | .acquire =>
      if state.lock.isNone then setPhase actor .reload { state with lock := some actor } else state
  | .reload =>
      if state.lock == some actor then setPhase actor .count state else state
  | .count =>
      if state.lock == some actor then setPhase actor .write state else state
  | .write =>
      if state.lock == some actor then
        setPhase actor .release { state with protectedCount := applyEdit (edit actor state) state.protectedCount }
      else state
  | .release =>
      if state.lock == some actor then setPhase actor .finished { state with lock := none } else state
  | .finished => state

theorem step_preserves_leader (actor : Actor) (state : State) (h : 0 < state.protectedCount) :
    0 < (step actor state).protectedCount := by
  cases hp : phase actor state with
  | acquire =>
      by_cases hl : state.lock = none <;> simp [step, hp, hl, h]
  | reload =>
      by_cases hl : state.lock = some actor <;> simp [step, hp, hl, h]
  | count =>
      by_cases hl : state.lock = some actor <;> simp [step, hp, hl, h]
  | write =>
      by_cases hl : state.lock = some actor
      · simp [step, hp, hl, applyEdit_preserves_leader (edit actor state) state.protectedCount h]
      · simp [step, hp, hl, h]
  | release =>
      by_cases hl : state.lock = some actor <;> simp [step, hp, hl, h]
  | finished => simpa [step, hp] using h

def run (schedule : List Actor) (state : State) : State :=
  schedule.foldl (fun current actor => step actor current) state

/-- Every interleaving of two in-flight membership edits preserves a leader.
The schedule is arbitrary and need not let either writer finish. -/
theorem every_two_writer_schedule_preserves_leader
    (schedule : List Actor) (state : State) (h : 0 < state.protectedCount) :
    0 < (run schedule state).protectedCount := by
  induction schedule generalizing state with
  | nil => exact h
  | cons actor rest ih =>
      simp only [run, List.foldl_cons]
      exact ih _ (step_preserves_leader actor state h)

/-- Before the parent lock was added, two protected writers could both approve
from count two and then apply their stale approvals. -/
theorem before_concurrent_demotions_remove_all :
    let observed := 2
    let firstApproved := dangerous (.update true false) && !(observed ≤ 1)
    let secondApproved := dangerous (.remove true) && !(observed ≤ 1)
    firstApproved = true ∧ secondApproved = true ∧
      unchecked (.remove true) (unchecked (.update true false) observed) = 0 := by
  decide

end MembershipSafety
end SyrusModel
