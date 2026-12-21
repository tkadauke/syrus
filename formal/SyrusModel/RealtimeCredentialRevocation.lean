/-!
# Revoked realtime credentials cannot receive later events

The model covers one established connection authenticated by either a browser
session or API token, one revocation, and two attempted deliveries. It checks
all event sequences of length four. A delivery revalidates the exact credential
that opened the connection; after revocation it closes the connection instead
of delivering. Database failures are represented by `readable = false` and
fail closed. Network buffering after `transmit` returns and credentials issued
after revocation are outside the domain.

`before_digest_only` retains the reachable violation in the previous version,
where only password-reset changes were noticed.
-/

namespace SyrusModel
namespace RealtimeCredentialRevocation

inductive Event where | revoke | deliver | unreadable deriving DecidableEq, Repr

structure State where
  credentialCurrent : Bool := true
  readable : Bool := true
  socketOpen : Bool := true
  deliveredAfterRevocation : Bool := false

def step (credentialFence : Bool) (s : State) : Event → State
  | .revoke => { s with credentialCurrent := false }
  | .unreadable => { s with readable := false }
  | .deliver =>
      if !s.socketOpen then s
      else if credentialFence && (!s.readable || !s.credentialCurrent) then { s with socketOpen := false }
      else { s with deliveredAfterRevocation := s.deliveredAfterRevocation || !s.credentialCurrent }

def run (credentialFence : Bool) : List Event → State
  | [] => {}
  | e :: es => es.foldl (step credentialFence) (step credentialFence {} e)

def events := [Event.revoke, .deliver, .unreadable]
def sequences : Nat → List (List Event)
  | 0 => [[]]
  | n + 1 => [] :: (sequences n).flatMap fun xs => events.map fun e => e :: xs

def safe (credentialFence : Bool) : Bool :=
  (sequences 4).all fun schedule => !(run credentialFence schedule).deliveredAfterRevocation

theorem revoked_credentials_stop_delivery : safe true = true := by native_decide
theorem before_digest_only : safe false = false := by native_decide

end RealtimeCredentialRevocation
end SyrusModel
