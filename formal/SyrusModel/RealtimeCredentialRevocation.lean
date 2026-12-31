/-!
# Revoked realtime credentials cannot receive later events

The model covers one established connection authenticated by either a browser
session or API token, revocation, and delivery split into its database check and
Action Cable hand-off. It exhausts all event sequences of length zero through
four (781 schedules). The check holds the rows used by revocation until the
hand-off: a revocation step attempted while the fence is held becomes pending
and completes when the hand-off releases the fence.
Database failures are represented by `unreadable` and fail closed. Network
buffering after `transmit` returns and credentials issued after revocation are
outside the domain.

`before_digest_only` retains the reachable violation in the previous version,
where only password-reset changes were noticed.
-/

namespace SyrusModel
namespace RealtimeCredentialRevocation

inductive Event where | revoke | revokeOther | check | handoff | unreadable deriving DecidableEq, Repr

structure State where
  credentialCurrent : Bool := true
  readable : Bool := true
  socketOpen : Bool := true
  deliveryAuthorized : Bool := false
  fenceHeld : Bool := false
  revocationPending : Bool := false
  revocationComplete : Bool := false
  deliveredAfterRevocation : Bool := false

def step (credentialFence : Bool) (s : State) : Event → State
  | .revokeOther => s -- A different token belonging to the same user.
  | .revoke =>
      if credentialFence && s.fenceHeld then { s with revocationPending := true }
      else { s with credentialCurrent := false, revocationComplete := true }
  | .unreadable => { s with readable := false }
  | .check =>
      if !s.socketOpen || s.deliveryAuthorized then s
      else if !s.readable || !s.credentialCurrent then { s with socketOpen := false }
      else { s with deliveryAuthorized := true, fenceHeld := credentialFence }
  | .handoff =>
      if !s.deliveryAuthorized then s
      else { s with
        deliveryAuthorized := false
        fenceHeld := false
        credentialCurrent := s.credentialCurrent && !s.revocationPending
        revocationPending := false
        revocationComplete := s.revocationComplete || s.revocationPending
        deliveredAfterRevocation := s.deliveredAfterRevocation || s.revocationComplete }

def run (credentialFence : Bool) : List Event → State
  | [] => {}
  | e :: es => es.foldl (step credentialFence) (step credentialFence {} e)

def events := [Event.revoke, .revokeOther, .check, .handoff, .unreadable]
def sequences : Nat → List (List Event)
  | 0 => [[]]
  | n + 1 => [] :: (sequences n).flatMap fun xs => events.map fun e => e :: xs

def safe (credentialFence : Bool) : Bool :=
  (sequences 4).all fun schedule => !(run credentialFence schedule).deliveredAfterRevocation

theorem independent_tokens :
    (run true [.revokeOther, .check]).deliveryAuthorized = true := by decide

theorem revoked_credentials_stop_delivery : safe true = true := by native_decide
theorem before_digest_only : safe false = false := by native_decide

end RealtimeCredentialRevocation
end SyrusModel
