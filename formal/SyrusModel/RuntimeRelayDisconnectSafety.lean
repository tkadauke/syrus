/-!
# A relay disconnect fails only calls dispatched by that connection

This models `RuntimeRelay::Hub::Link#handle_hello`, `#pump`,
`#owns_connection?`, `#disconnected!`, `#dispatch_pending`, and
`#fail_dispatched_calls`. A call records the connection that changed it from
pending to dispatched. Replacing a Link changes the daemon row first, so the
old Link can no longer dispatch, then fails only calls bearing the old
connection id. Dispatch holds a lock on that daemon row while it checks
ownership, claims calls, and sends them, so replacement and dispatch are the
atomic `connect` and `dispatch` actions below. A later disconnect likewise
settles only its own calls.

Ruby obtains each connection id from `SecureRandom.uuid`. The model abstracts
that generator as `nextConnection`: every `connect` consumes a fresh token.
The theorem therefore assumes UUID uniqueness, rather than permitting the same
connection identity to be reissued to a replacement Link.

`workerWideDisconnect_is_unsafe` preserves the pre-fix behavior as a named
counterexample: after connection 2 dispatches, connection 1's late disconnect
fails that call even though connection 2 has not ended.
-/

namespace SyrusModel
namespace RuntimeRelayDisconnectSafety

inductive CallState where
  | pending | dispatched | failedReconnected | failedDisconnected
  deriving DecidableEq, Repr

structure Call where
  state : CallState
  connection : Option Nat
  dispatches : Nat
  dispatchConnectionEnded : Bool
  deriving DecidableEq, Repr

structure World where
  current : Option Nat
  nextConnection : Nat
  call : Call
  deriving DecidableEq, Repr

inductive Action where
  | connect
  | dispatch (connection : Nat)
  | disconnect (connection : Nat)

def initial : World :=
  ⟨none, 0, ⟨.pending, none, 0, false⟩⟩

def apply (world : World) : Action -> World
  | .connect =>
      let call := if world.call.state = .dispatched then
        ⟨.failedReconnected, world.call.connection, world.call.dispatches,
          true⟩
      else world.call
      ⟨some world.nextConnection, world.nextConnection + 1, call⟩
  | .dispatch connection =>
      if world.current = some connection ∧ world.call.state = .pending then
        ⟨world.current, world.nextConnection, ⟨.dispatched, some connection,
          world.call.dispatches + 1, world.call.dispatchConnectionEnded⟩⟩
      else world
  | .disconnect connection =>
      let current := if world.current = some connection then none else world.current
      let call := if world.call.state = .dispatched ∧ world.call.connection = some connection then
        ⟨.failedDisconnected, world.call.connection, world.call.dispatches, true⟩
      else world.call
      ⟨current, world.nextConnection, call⟩

def Safe (world : World) : Prop :=
  world.call.dispatches ≤ 1 ∧
  (world.call.state = .pending -> world.call.dispatches = 0) ∧
  (world.call.state = .dispatched ->
    world.call.connection = world.current ∧ world.call.dispatches = 1) ∧
  (world.call.state = .failedReconnected ->
    world.call.dispatchConnectionEnded = true) ∧
  (world.call.state = .failedDisconnected ->
    world.call.dispatchConnectionEnded = true)

theorem initial_safe : Safe initial := by
  simp [Safe, initial]

theorem apply_safe (world : World) (action : Action) (safe : Safe world) :
    Safe (apply world action) := by
  rcases safe with ⟨dispatchOnce, pendingCount, dispatchedOwned, reconnectedEnded, disconnectedEnded⟩
  cases action with
  | connect =>
      simp only [apply]
      split <;> simp_all [Safe]
  | dispatch connection =>
      simp only [apply]
      split <;> simp_all [Safe]
  | disconnect connection =>
      simp only [apply]
      split <;> split <;> simp_all [Safe]

def run : World -> List Action -> World
  | world, [] => world
  | world, action :: rest => run (apply world action) rest

theorem run_safe (world : World) (schedule : List Action) (safe : Safe world) :
    Safe (run world schedule) := by
  induction schedule generalizing world with
  | nil => exact safe
  | cons action rest ih => exact ih (apply world action) (apply_safe world action safe)

theorem every_interleaving_safe (schedule : List Action) :
    Safe (run initial schedule) := by
  exact run_safe initial schedule initial_safe

def workerWideDisconnect (world : World) (closingConnection : Nat) : World :=
  let current := if world.current = some closingConnection then none else world.current
  let call := if world.call.state = .dispatched then
    ⟨.failedDisconnected, world.call.connection, world.call.dispatches,
      decide (world.call.connection = some closingConnection)⟩
  else world.call
  ⟨current, world.nextConnection, call⟩

def replacementDispatched : World :=
  ⟨some 2, 3, ⟨.dispatched, some 2, 1, false⟩⟩

example : Safe replacementDispatched := by
  simp [Safe, replacementDispatched]

theorem workerWideDisconnect_is_unsafe :
    ¬ Safe (workerWideDisconnect replacementDispatched 1) := by
  simp [Safe, workerWideDisconnect, replacementDispatched]

end RuntimeRelayDisconnectSafety
end SyrusModel
