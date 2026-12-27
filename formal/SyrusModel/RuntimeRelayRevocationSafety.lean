/-!
# A revoked relay daemon never owns a ready link

This models credential verification and worker matching, the Action Cable
connection, `RuntimeRelay::Hub::Link#handle_hello`, guarded frame handling,
and `RuntimeRelayDaemon#connected?`. `DurablyReady` distinguishes the Link's
process-local state from the durable ownership row: revocation may leave the
local state at `ready` until the next pump or frame closes it, but clearing the
row makes the link immediately not durably ready. Row creation and subsequent
access use the same per-worker lock protocol, so revocation and hello serialize
even for a worker that has never connected. Frames take the same row lock before
producing any effect.

Tokens contain only a worker key, so revocation is deliberately permanent for
that key: issuing another token cannot make `revoked` false.

`uncheckedHello_after_revoke_is_unsafe` retains the pre-fix interleaving as a
named counterexample. It reads `revoked = false`, revocation commits, and the
stale hello write restores ownership.
-/

namespace SyrusModel
namespace RuntimeRelayRevocationSafety

inductive LinkState where
  | awaitingHello | ready | closed
  deriving DecidableEq, Repr

structure World where
  credentialWorker : Nat
  revoked : Bool
  owner : Option Nat
  link : LinkState
  acceptedFrames : Nat
  deriving DecidableEq, Repr

inductive Action where
  | hello (claimedWorker : Nat)
  | revoke
  | frame

def initial (worker : Nat) : World :=
  ⟨worker, false, none, .awaitingHello, 0⟩

def apply (world : World) : Action → World
  | .hello claimed =>
      if claimed = world.credentialWorker ∧ !world.revoked then
        { world with owner := some world.credentialWorker, link := .ready }
      else
        { world with link := .closed }
  | .revoke =>
      { world with revoked := true, owner := none }
  | .frame =>
      if world.link = .ready ∧ !world.revoked ∧ world.owner = some world.credentialWorker then
        { world with acceptedFrames := world.acceptedFrames + 1 }
      else
        { world with link := .closed }

def DurablyReady (world : World) : Prop :=
  world.link = .ready ∧ world.owner.isSome

def Safe (world : World) : Prop :=
  DurablyReady world →
    !world.revoked ∧ world.owner = some world.credentialWorker

theorem initial_safe (worker : Nat) : Safe (initial worker) := by
  simp [Safe, DurablyReady, initial]

theorem apply_safe (world : World) (action : Action) (safe : Safe world) :
    Safe (apply world action) := by
  cases action <;> simp_all [apply, Safe, DurablyReady] <;> split <;> simp_all

def run : World → List Action → World
  | world, [] => world
  | world, action :: rest => run (apply world action) rest

theorem run_safe (world : World) (schedule : List Action) (safe : Safe world) :
    Safe (run world schedule) := by
  induction schedule generalizing world with
  | nil => exact safe
  | cons action rest ih => exact ih (apply world action) (apply_safe world action safe)

theorem every_interleaving_safe (worker : Nat) (schedule : List Action) :
    Safe (run (initial worker) schedule) := by
  exact run_safe (initial worker) schedule (initial_safe worker)

def uncheckedHelloAfterRead (world : World) : World :=
  { world with owner := some world.credentialWorker, link := .ready }

def revokedAfterHelloRead : World :=
  ⟨7, true, none, .awaitingHello, 0⟩

theorem uncheckedHello_after_revoke_is_unsafe :
    ¬ Safe (uncheckedHelloAfterRead revokedAfterHelloRead) := by
  simp [Safe, DurablyReady, uncheckedHelloAfterRead, revokedAfterHelloRead]

end RuntimeRelayRevocationSafety
end SyrusModel
