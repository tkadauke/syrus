/-!
# Every relay caller returns by its deadline

This models `RuntimeRelay::WorkerRelay#call` and `#await`, hub expiry, the
deadline predicate on `RuntimeRelayCall`, and the initial connectivity verdict
from `RuntimeRelay::Liveness.for_worker`. A caller whose worker is not live
returns an immediate typed disconnection error. An admitted caller observes
daemon settlement, hub expiry, daemon disconnection, and its own polls as
separate, arbitrarily interleaved transitions.

The suspected bug does not reproduce. Expiry is not owned by the hub:
`WorkerRelay#await` performs the same guarded terminal write. Losing the daemon
after admission therefore cannot leave a caller waiting for a hub tick.

As every liveness result must, the headline theorem states its scheduler
fairness premise explicitly: after an arbitrary prefix of concurrent actions,
the caller gets one poll between the deadline and the deadline plus one poll
interval. The prefix must not have advanced beyond that poll's observation
time. Actions before and after that fair poll are otherwise unrestricted. The
proof is unbounded in the deadline, poll interval, and schedule lengths.

The model abstracts reload plus the guarded expiry write into one `awaitPoll`
transition. `terminalRow` covers a result and every typed terminal error; their
exact mapping and the first-writer-wins race are the safety model's concern.
-/

namespace SyrusModel
namespace RuntimeRelayCallLiveness

inductive Liveness where
  | live | inconclusive | dead
  deriving DecidableEq, Repr

inductive Outcome where
  | waiting | result | typedError
  deriving DecidableEq, Repr

structure State where
  deadline : Nat
  now : Nat
  outcome : Outcome
  deriving DecidableEq, Repr

/-- Concurrent observations are individual scheduler steps. Timestamps model
the simulated clock used by the Ruby conformance fixture. -/
inductive Observation where
  | terminalRow (now : Nat) (result : Bool)
  | hubExpire (now : Nat)
  | daemonDisconnected (now : Nat)
  | awaitPoll (now : Nat)
  deriving DecidableEq, Repr

/-- `call` admits work only for the live liveness verdict. -/
def call (deadline : Nat) : Liveness -> State
  | .live => { deadline, now := 0, outcome := .waiting }
  | .inconclusive | .dead => { deadline, now := 0, outcome := .typedError }

/-- One atomic observation. Once the caller has returned, later actors cannot
change either its outcome or its return time. -/
def step (state : State) (observation : Observation) : State :=
  if state.outcome != .waiting then state
  else
    match observation with
    | .terminalRow now result =>
        { state with now, outcome := if result then .result else .typedError }
    | .hubExpire now =>
        if state.deadline ≤ now then { state with now, outcome := .typedError }
        else { state with now }
    | .daemonDisconnected now => { state with now }
    | .awaitPoll now =>
        if state.deadline ≤ now then { state with now, outcome := .typedError }
        else { state with now }

def run : State -> List Observation -> State
  | state, [] => state
  | state, observation :: rest => run (step state observation) rest

def ReturnedBy (state : State) (bound : Nat) : Prop :=
  state.outcome != .waiting ∧ state.now ≤ bound

theorem step_preserves_deadline (state : State) (observation : Observation) :
    (step state observation).deadline = state.deadline := by
  unfold step
  split
  · rfl
  · cases observation with
    | terminalRow => rfl
    | hubExpire now =>
        by_cases elapsed : state.deadline ≤ now <;> simp [elapsed]
    | daemonDisconnected => rfl
    | awaitPoll now =>
        by_cases elapsed : state.deadline ≤ now <;> simp [elapsed]

theorem run_preserves_deadline (state : State)
    (schedule : List Observation) :
    (run state schedule).deadline = state.deadline := by
  induction schedule generalizing state with
  | nil => rfl
  | cons observation rest ih =>
      rw [run, ih, step_preserves_deadline]

theorem non_live_returns_immediately (deadline : Nat) (liveness : Liveness)
    (notLive : liveness ≠ .live) :
    ReturnedBy (call deadline liveness) 0 := by
  cases liveness <;> simp_all [call, ReturnedBy]

theorem run_append (state : State) (first second : List Observation) :
    run state (first ++ second) = run (run state first) second := by
  induction first generalizing state with
  | nil => rfl
  | cons observation rest ih =>
      simp only [List.cons_append, run]
      exact ih (step state observation)

theorem step_preserves_returned_by (state : State) (observation : Observation)
    (bound : Nat) (returned : ReturnedBy state bound) :
    ReturnedBy (step state observation) bound := by
  rcases returned with ⟨finished, within⟩
  simp [step, finished, ReturnedBy, within]

theorem run_preserves_returned_by (state : State)
    (schedule : List Observation) (bound : Nat)
    (returned : ReturnedBy state bound) :
    ReturnedBy (run state schedule) bound := by
  induction schedule generalizing state with
  | nil => exact returned
  | cons observation rest ih =>
      exact ih (step state observation)
        (step_preserves_returned_by state observation bound returned)

theorem fair_poll_returns (state : State) (observedAt bound : Nat)
    (ordered : state.now ≤ observedAt)
    (elapsed : state.deadline ≤ observedAt)
    (within : observedAt ≤ bound) :
    ReturnedBy (step state (.awaitPoll observedAt)) bound := by
  cases outcome : state.outcome with
  | waiting => simp [step, outcome, elapsed, ReturnedBy, within]
  | result => simp [step, outcome, ReturnedBy, Nat.le_trans ordered within]
  | typedError => simp [step, outcome, ReturnedBy, Nat.le_trans ordered within]

/-- For every concurrent-action prefix and suffix, a caller scheduled for a
poll no later than one poll interval after its deadline has returned by that
bound. This is the scheduler fairness premise mirrored by the fixture clock. -/
theorem every_admitted_call_returns_by_deadline_plus_one_poll
    (deadline pollInterval observedAt : Nat)
    (before after : List Observation)
    (ordered : (run (call deadline .live) before).now ≤ observedAt)
    (elapsed : deadline ≤ observedAt)
    (fair : observedAt ≤ deadline + pollInterval) :
    ReturnedBy
      (run (call deadline .live)
        (before ++ .awaitPoll observedAt :: after))
      (deadline + pollInterval) := by
  rw [run_append]
  simp only [run]
  apply run_preserves_returned_by
  apply fair_poll_returns
  · exact ordered
  · simpa [run_preserves_deadline, call] using elapsed
  · exact fair

end RuntimeRelayCallLiveness
end SyrusModel
