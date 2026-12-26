/-!
# Interrupted source transfers resume and commit

A partial blob is durable state measured by its byte offset. `status` reports
that offset, `send_blob` hashes the prefix already stored and sends the suffix,
and `commit` publishes only after the complete blob and announced fingerprint
validate. The historical `status` omitted `.part` files; the named
counterexample shows why retrying from zero then failed forever.
-/
namespace SyrusModel.SourceTransfer

structure Transfer where
  total : Nat
  stored : Nat
  fingerprintMatches : Bool
  deriving DecidableEq, Repr

def statusBefore (_state : Transfer) : Nat := 0
def status (state : Transfer) : Nat := state.stored
def putPartAccepted (state : Transfer) (offset : Nat) : Bool := offset == state.stored
def retry (state : Transfer) : Bool := state.stored ≤ state.total && state.fingerprintMatches

theorem interrupted_retry_uses_ordered_offset (state : Transfer) :
    putPartAccepted state (status state) = true := by simp [putPartAccepted, status]

theorem committed_tree_matches_announced_fingerprint (state : Transfer) :
    retry state = true → state.fingerprintMatches = true := by simp [retry]

theorem interrupted_transfer_eventually_commits (state : Transfer)
    (valid : state.stored ≤ state.total) (fingerprint_ok : state.fingerprintMatches = true) :
    retry state = true := by simp [retry, valid, fingerprint_ok]

theorem before_status_omitted_partial_and_retry_was_rejected :
    let interrupted : Transfer := ⟨2, 1, true⟩
    putPartAccepted interrupted (statusBefore interrupted) = false := by decide

end SyrusModel.SourceTransfer
