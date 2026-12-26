/-!
# Relayed calls dispatch and settle exactly once for their own worker

This models the guarded writes in `RuntimeRelay::Hub::Link#dispatch_pending`,
`#complete_call`, and `#expire_calls`, plus the caller-side expiry in
`RuntimeRelay::WorkerRelay#await`. A call starts pending, may be claimed for
dispatch once, and may enter a terminal state only once. A response carries
the worker identity of the Link that received it and can complete the call
only when that identity matches the call's worker.

The suspected race does not reproduce in Ruby: every competing writer includes
the still-open source state in its SQL predicate, and response lookup includes
`worker_key`. Consequently the first terminal write wins and later expiry or
response writes affect zero rows. The model treats each conditional database
update as one atomic transition; transport failure after a successful claim is
outside this safety property (disconnect cleanup settles such calls as failed).
-/

namespace SyrusModel
namespace RuntimeRelayCallSafety

inductive State where
  | pending | dispatched | completed | failed | expired | cancelled
  deriving DecidableEq, Repr

structure Call where
  worker : Nat
  state : State
  dispatches : Nat
  settlements : Nat
  deriving DecidableEq, Repr

inductive Action where
  | dispatch (worker : Nat)
  | respond (worker : Nat) (ok : Bool)
  | hubExpire (worker : Nat)
  | callerExpire

def terminal : State -> Bool
  | .completed | .failed | .expired | .cancelled => true
  | .pending | .dispatched => false

def apply (call : Call) : Action -> Call
  | .dispatch worker =>
      if call.worker = worker ∧ call.state = .pending then
        { call with state := .dispatched, dispatches := call.dispatches + 1 }
      else call
  | .respond worker ok =>
      if call.worker = worker ∧ call.state = .dispatched then
        match ok with
        | true => { call with state := .completed, settlements := call.settlements + 1 }
        | false => { call with state := .failed, settlements := call.settlements + 1 }
      else call
  | .hubExpire worker =>
      if call.worker = worker ∧ (call.state = .pending ∨ call.state = .dispatched) then
        { call with state := .expired, settlements := call.settlements + 1 }
      else call
  | .callerExpire =>
      if call.state = .pending ∨ call.state = .dispatched then
        { call with state := .expired, settlements := call.settlements + 1 }
      else call

def run : Call -> List Action -> Call
  | call, [] => call
  | call, action :: rest => run (apply call action) rest

def Safe (call : Call) : Prop :=
  call.dispatches <= 1 /\ call.settlements <= 1 /\
    (call.state = .pending -> call.dispatches = 0 /\ call.settlements = 0) /\
    (call.state = .dispatched -> call.dispatches = 1 /\ call.settlements = 0) /\
    (terminal call.state = true -> call.settlements = 1)

def initial (worker : Nat) : Call :=
  { worker, state := .pending, dispatches := 0, settlements := 0 }

theorem initial_safe (worker : Nat) : Safe (initial worker) := by
  simp [Safe, initial, terminal]

theorem apply_safe (call : Call) (action : Action) (safe : Safe call) :
    Safe (apply call action) := by
  rcases safe with ⟨dispatchOnce, settleOnce, pendingCounts, dispatchedCounts, terminalCount⟩
  cases action with
  | dispatch worker =>
      simp only [apply]
      split <;> simp_all [Safe, terminal]
  | respond worker ok =>
      simp only [apply]
      split
      · cases ok <;> simp_all [Safe, terminal]
      · exact ⟨dispatchOnce, settleOnce, pendingCounts, dispatchedCounts, terminalCount⟩
  | hubExpire worker =>
      simp only [apply]
      split
      · rename_i matched
        rcases matched.2 with pending | dispatched
        · have counts := pendingCounts pending
          simp_all [Safe, terminal]
        · have counts := dispatchedCounts dispatched
          simp_all [Safe, terminal]
      · exact ⟨dispatchOnce, settleOnce, pendingCounts, dispatchedCounts, terminalCount⟩
  | callerExpire =>
      simp only [apply]
      split
      · rename_i openState
        rcases openState with pending | dispatched
        · have counts := pendingCounts pending
          simp_all [Safe, terminal]
        · have counts := dispatchedCounts dispatched
          simp_all [Safe, terminal]
      · exact ⟨dispatchOnce, settleOnce, pendingCounts, dispatchedCounts, terminalCount⟩

theorem run_safe (call : Call) (schedule : List Action) (safe : Safe call) :
    Safe (run call schedule) := by
  induction schedule generalizing call with
  | nil => exact safe
  | cons action rest ih => exact ih (apply call action) (apply_safe call action safe)

theorem every_interleaving_safe (worker : Nat) (schedule : List Action) :
    Safe (run (initial worker) schedule) := by
  exact run_safe (initial worker) schedule (initial_safe worker)

theorem terminal_state_is_never_overwritten (call : Call) (action : Action)
    (finished : terminal call.state = true) :
    apply call action = call := by
  cases call with
  | mk worker state dispatches settlements =>
      cases action <;> cases state <;> simp_all [apply, terminal]

theorem foreign_worker_cannot_settle (call : Call) (worker : Nat)
    (different : call.worker ≠ worker) (ok : Bool) :
    apply call (.respond worker ok) = call := by
  simp [apply, different]

end RuntimeRelayCallSafety
end SyrusModel
