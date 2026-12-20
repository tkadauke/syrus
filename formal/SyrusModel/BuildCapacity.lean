/-!
# Runtime image build admission respects the global cap

`RuntimeImages::Builds::Orchestrator#claim` admits a queued build request if
fewer than `max_concurrent_builds` are in flight. Each claimer runs `acquire`,
`check`, admission, `release`. Before the fix each claim held only its own
namespace lock; after it, every claim first takes one instance-wide lock.
-/

namespace SyrusModel
namespace BuildCapacity

inductive Pc
  | start | locked | checked (ok : Bool) | done
  deriving DecidableEq, Repr

structure State where
  pcs : List Pc
  inFlight : Nat
  holder : List (Option Nat)
  deriving DecidableEq, Repr

def keyOf (global : Bool) (i : Nat) : Nat := if global then 0 else i
def cap : Nat := 1

def setAt {α} : List α → Nat → α → List α
  | [], _, _ => []
  | _ :: t, 0, v => v :: t
  | h :: t, n + 1, v => h :: setAt t n v

def step (global : Bool) (s : State) (i : Nat) : Option State :=
  let k := keyOf global i
  match s.pcs.getD i .done with
  | .start =>
    if s.holder.getD k none == none then
      some { s with pcs := setAt s.pcs i .locked, holder := setAt s.holder k (some i) }
    else none
  | .locked => some { s with pcs := setAt s.pcs i (.checked (decide (s.inFlight < cap))) }
  | .checked ok =>
    some { s with pcs := setAt s.pcs i .done, inFlight := if ok then s.inFlight + 1 else s.inFlight,
                  holder := setAt s.holder k none }
  | .done => none

def init : State := { pcs := [.start, .start], inFlight := 0, holder := [none, none] }

def reach (global : Bool) : Nat → List State
  | 0 => [init]
  | n + 1 =>
    let prev := reach global n
    prev ++ prev.flatMap (fun s => [0, 1].filterMap (step global s))

/-- A six-step bounded search finds the complete two-claimer counterexample. -/
theorem per_namespace_lock_oversubscribes :
    (reach false 6).any (fun s => s.inFlight > cap) = true := by native_decide

/-- A six-step bounded search covers every complete two-claimer schedule. -/
theorem global_lock_respects_cap :
    (reach true 6).all (fun s => s.inFlight ≤ cap) = true := by native_decide

/-- A six-step bounded search reaches a state where both claimers finish. -/
theorem six_steps_finish :
    (reach true 6).any (fun s => s.pcs = [.done, .done]) = true := by native_decide

end BuildCapacity
end SyrusModel
