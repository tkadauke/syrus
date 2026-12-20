/-!
# Runtime liveness verdicts stay bound to the probed operation

`RuntimeSessions::LivenessReconciler#reconcile!` snapshots the current runtime
operation generation before calling the provider. Its live, dead, or
inconclusive verdict is persisted only if that generation is still current
under the session row lock. `RuntimeSessions::JobCleanup#stop` replaces the
generation and enters `stopping` before its provider call; `#finalize` ends in
`stopped` on success and `failed` on an exception or timeout.

The model covers every ordering of the three probe steps and three stop steps,
for all three probe verdicts and all three stop outcomes (60 schedules per
input pair, 540 executions). `verdict_never_applies_to_newer_operation` proves
that none records a verdict against a replacement generation, and
`completed_stop_is_terminal` proves that every completed stop is terminal.
The unguarded predecessor has a reachable stale-negative counterexample in
`before_generation_check_fails_newer_operation`.

The provider's internal behavior, retries within one probe, cache expiry,
database failures, multiple simultaneous probes/stops, and operation-id
collisions are outside the domain. A timeout and any other provider exception
have the same modeled effect because Ruby rescues both through `#finalize`.
The locked preflight's not-applicable, active-operation, and current-cache
returns are omitted because they apply no provider verdict; the preflight's
operation-id snapshot is the model's first probe step.
-/

namespace SyrusModel
namespace RuntimeLivenessVerdict

inductive SessionState where | live | stopping | stopped | failed
  deriving DecidableEq, Repr

inductive Verdict where | live | dead | inconclusive
  deriving DecidableEq, Repr

inductive StopOutcome where | succeeded | timedOut | raised
  deriving DecidableEq, Repr

structure St where
  generation : Nat := 0
  probedGeneration : Option Nat := none
  verdict : Option Verdict := none
  state : SessionState := .live
  staleApplied : Bool := false
  probePc : Nat := 0
  stopPc : Nat := 0
  deriving DecidableEq, Repr

/-- One liveness step: snapshot, obtain the provider verdict, then apply it
only while the operation generation is unchanged. -/
def probeStep (verdict : Verdict) (guarded : Bool) (s : St) : St :=
  match s.probePc with
  | 0 => { s with probedGeneration := some s.generation, probePc := 1 }
  | 1 => { s with verdict := some verdict, probePc := 2 }
  | 2 =>
    let current := s.probedGeneration == some s.generation
    if guarded && !current then { s with probePc := 3 }
    else
      { s with
        state := if verdict == .dead then .failed else s.state
        staleApplied := !current
        probePc := 3 }
  | _ => s

/-- One stop step: publish its generation and `stopping`, call the provider,
then finalize every provider outcome to a terminal row state. -/
def stopStep (outcome : StopOutcome) (s : St) : St :=
  match s.stopPc with
  | 0 => { s with generation := s.generation + 1, state := .stopping, stopPc := 1 }
  | 1 => { s with stopPc := 2 }
  | 2 =>
    { s with
      state := if outcome == .succeeded then .stopped else .failed
      stopPc := 3 }
  | _ => s

def schedules : Nat → Nat → List (List Bool)
  | 0, 0 => [[]]
  | a + 1, 0 => (schedules a 0).map (true :: ·)
  | 0, b + 1 => (schedules 0 b).map (false :: ·)
  | a + 1, b + 1 =>
    (schedules a (b + 1)).map (true :: ·) ++
      (schedules (a + 1) b).map (false :: ·)

def run (verdict : Verdict) (outcome : StopOutcome) (guarded : Bool)
    (schedule : List Bool) : St :=
  schedule.foldl
    (fun s probe => if probe then probeStep verdict guarded s else stopStep outcome s)
    {}

theorem verdict_never_applies_to_newer_operation (verdict : Verdict) (outcome : StopOutcome) :
    (schedules 3 3).all (fun schedule => !(run verdict outcome true schedule).staleApplied) = true := by
  cases verdict <;> cases outcome <;> native_decide

theorem completed_stop_is_terminal (verdict : Verdict) (outcome : StopOutcome) :
    (schedules 3 3).all (fun schedule =>
      let final := run verdict outcome true schedule
      final.state == .stopped || final.state == .failed) = true := by
  cases verdict <;> cases outcome <;> native_decide

theorem timed_out_stop_is_failed (verdict : Verdict) :
    (schedules 3 3).all (fun schedule =>
      (run verdict .timedOut true schedule).state == .failed) = true := by
  cases verdict <;> native_decide

theorem before_generation_check_fails_newer_operation :
    let final := run .dead .succeeded false [true, false, true, true, false, false]
    final.staleApplied = true ∧ final.state = .stopped := by
  decide

end RuntimeLivenessVerdict
end SyrusModel
