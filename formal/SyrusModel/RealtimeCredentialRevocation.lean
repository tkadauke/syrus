/-!
# Revoked realtime credentials cannot receive later events

The model covers one established connection authenticated by either a browser
session or API token, revocation, and delivery split into its database check and
Action Cable hand-off. It exhausts all event sequences of length zero through
four (781 schedules). The check holds the rows used by revocation until the
hand-off: a revocation step attempted while the fence is held becomes pending
and completes when the hand-off releases the fence.
For bearer authentication, User.authenticate_api_token first looks for the
encrypted Default value, then the owner of a matching named token digest.
A miss rejects the connection before the initial state. We assume each secret
identifies one credential and that revocation selects exactly the requested
credential under its owner (no ID clears Default, an ID deletes that named row).
Thus revokeOther leaves the observed credential alone. The model abstracts
away delays from contention on the shared user lock.

On an established connection, credentialCurrent represents a match for the
same owner and secret in either store. A missing owner or a miss in both
stores after revocation makes this false, so the next check refuses delivery.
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

def run (credentialFence : Bool) (schedule : List Event) : State :=
  schedule.foldl (step credentialFence) {}

def events := [Event.revoke, .revokeOther, .check, .handoff, .unreadable]
def sequences : Nat → List (List Event)
  | 0 => [[]]
  | n + 1 => [] :: (sequences n).flatMap fun xs => events.map fun e => e :: xs

def safe (credentialFence : Bool) : Bool :=
  (sequences 4).all fun schedule => !(run credentialFence schedule).deliveredAfterRevocation

/-- Inserting a different token's revocation anywhere preserves the entire observed state. -/
theorem independent_tokens (prefixEvents suffixEvents : List Event) :
    run true (prefixEvents ++ .revokeOther :: suffixEvents) =
      run true (prefixEvents ++ suffixEvents) := by
  simp only [run, List.foldl_append, List.foldl_cons]
  rfl

theorem revoked_credentials_stop_delivery : safe true = true := by native_decide
theorem before_digest_only : safe false = false := by native_decide

end RealtimeCredentialRevocation
end SyrusModel
