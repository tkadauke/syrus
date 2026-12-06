import SyrusModel.BuildAdmission
import SyrusModel.Oracle.Protocol

/-!
# Conformance backfill: runtime image build admission

`BuildAdmission` was a `none`/`concurrency` model. Its fixed code (`step
true`: every claim takes the one instance-wide lock first) is compared here as
a schedule: two claimers in different namespaces, a global cap of one, and a
sequence of picks, each asking one claimer to take its next step. The spec
under `spec/formal/` replays each schedule with two real
`Orchestrator#claim` calls, one per Fiber, behind a lock arbiter keyed by the
rows they lock.
-/

namespace SyrusModel
namespace Oracle

open Lean
open BuildAdmission (State Pc step)

/-! ## `build_admission`: `RuntimeImages::Builds::Orchestrator#claim` -/

structure BuildAdmissionInput where
  /-- Builds already in flight (in a third namespace) before either claim. -/
  already_in_flight : Nat
  /-- Which claimer (0 or 1) takes its next step, in order. -/
  picks : List Nat
  deriving ToJson, FromJson

structure BuildAdmissionOutput where
  /-- One per pick: `blocked` (the lock is held by the other claimer),
  `locked`, `checked_ok`, `checked_full`, `admitted` or `rejected`. -/
  events : List String
  /-- Builds in flight at the end. -/
  in_flight : Nat
  deriving ToJson, FromJson

def admissionInit (n : Nat) : State := { BuildAdmission.init with inFlight := n }

/-- What claimer `i`'s pick does in state `s`, by the model's `step true`. -/
def admissionEvent (s : State) (i : Nat) : String × State :=
  match step true s i with
  | none => ("blocked", s)
  | some s' =>
    let name := match s.pcs.getD i .done, s'.pcs.getD i .done with
      | .start, _ => "locked"
      | .locked, .checked true => "checked_ok"
      | .locked, _ => "checked_full"
      | .checked true, _ => "admitted"
      | _, _ => "rejected"
    (name, s')

def admissionAnswer (j : BuildAdmissionInput) : Except String BuildAdmissionOutput := do
  let mut s := admissionInit j.already_in_flight
  let mut events := #[]
  for i in j.picks do
    unless i < 2 do throw s!"claimer {i} out of range"
    if s.pcs.getD i .done == .done then throw s!"claimer {i} has already finished"
    let (e, s') := admissionEvent s i
    events := events.push e
    s := s'
  pure { events := events.toList, in_flight := s.inFlight }

/-- Every schedule that runs both claimers to the end, where a pick that is
blocked is always followed by a pick that makes progress (a blocked pick
changes nothing, so repeating it adds no interleaving). -/
def admissionSchedules : Nat → State → Bool → List (List Nat)
  | 0, _, _ => []
  | f + 1, s, prevBlocked =>
    if s.pcs.all (· == .done) then [[]] else
    [0, 1].flatMap fun i =>
      if s.pcs.getD i .done == .done then [] else
      match step true s i with
      | some s' => (admissionSchedules f s' false).map (i :: ·)
      | none => if prevBlocked then [] else (admissionSchedules f s true).map (i :: ·)

/-- Six progress steps and at most six blocked picks between them. -/
def admissionCases : List BuildAdmissionInput :=
  [0, 1].flatMap fun n => (admissionSchedules 13 (admissionInit n) false).map fun p => ⟨n, p⟩

def buildAdmission : Model :=
  Model.ofPartial "build_admission" .fixture admissionAnswer admissionCases

-- Both starting counts have schedules, each of which also blocks a claimer.
#guard admissionCases.length == 16
#guard admissionCases.all fun c => (admissionAnswer c).toOption.isSome
-- Every schedule respects the cap, as `global_lock_respects_cap` proves for
-- the reachable states: from an empty pool exactly one claim is admitted, and
-- from a full one none is.
#guard admissionCases.all fun c => match admissionAnswer c with
  | .ok o => o.in_flight ≤ BuildAdmission.cap && (o.events.filter (· == "admitted")).length == 1 - c.already_in_flight
  | .error _ => false
-- The schedule that defeats the namespace locks: claimer 1 is blocked here.
#guard (admissionAnswer ⟨0, [0, 1, 0, 0, 1, 1, 1]⟩).toOption.map (·.events) ==
  some ["locked", "blocked", "checked_ok", "admitted", "locked", "checked_full", "rejected"]

def backfillJModels : List Model := [buildAdmission]

end Oracle
end SyrusModel
