/-!
# Interrupted source transfers resume and commit

The model follows one blob at chunk granularity. `stored` is the durable
`.part` length expressed as chunks; `status` reports it, a retry sends exactly
the next chunk at that offset, and one further retry step commits once every
chunk is present. Competing writers and retry workers are separate events.
Ruby's `with_session` lock linearizes them, so every event is one completed
locked store operation; a writer using a stale offset is rejected and stutters.

The model deliberately abstracts byte contents, base64 decoding, and the
per-part/per-file/total byte limits: successful events mean those validations
passed, while `Tampered` and `LimitExceeded` paths make no durable progress.
The `final: true` digest check and `.part` rename are represented by reaching
`stored = total` only when `blobMatches` is true. Manifest-part persistence is
omitted because it occurs after blob delivery and is replaced on every retry.
`commit`'s manifest validation, missing-blob checks, installation, and cleanup
are represented by the guarded `committed := true` transition. The announced
fingerprint comparison is `fingerprintMatches`; every other commit failure
stutters. Filesystem, transport, deadline, and source-mutation failures are
outside liveness: fairness requires that a retry worker eventually completes
each enabled retry step. They remain safety-preserving stutters.

The historical `status` omitted `.part` files. Its named counterexample shows
that retrying at zero after one stored chunk is rejected forever.
-/
namespace SyrusModel.SourceTransfer

structure Transfer where
  total : Nat
  stored : Nat
  blobMatches : Bool
  fingerprintMatches : Bool
  committed : Bool := false
  deriving DecidableEq, Repr

def statusBefore (_state : Transfer) : Nat := 0
def status (state : Transfer) : Nat := state.stored

/-- `put_part`: only the current offset advances; invalid/stale writes stutter. -/
def putPart (state : Transfer) (offset : Nat) : Transfer :=
  if offset = state.stored ∧ state.stored < state.total ∧ state.blobMatches
  then { state with stored := state.stored + 1 }
  else state

/-- One fair retry action: send one missing chunk, or commit a complete blob. -/
def retryStep (state : Transfer) : Transfer :=
  if state.committed then state
  else if state.stored < state.total then putPart state (status state)
  else if state.stored = state.total ∧ state.blobMatches ∧ state.fingerprintMatches
  then { state with committed := true }
  else state

inductive Event where
  | retry
  | writer (offset : Nat)
  deriving DecidableEq, Repr

def step (state : Transfer) : Event → Transfer
  | .retry => retryStep state
  | .writer offset => putPart state offset

def run (state : Transfer) (events : List Event) : Transfer :=
  events.foldl step state

/-- Repeating retry is the explicit fair suffix used by the liveness theorem. -/
def retryFor : Nat → Transfer → Transfer
  | 0, state => state
  | n + 1, state => retryFor n (retryStep state)

theorem step_preserves_commit_safety (state : Transfer) (event : Event)
    (safe : state.committed = true → state.fingerprintMatches = true) :
    (step state event).committed = true → (step state event).fingerprintMatches = true := by
  cases event with
  | writer offset =>
      simp only [step, putPart]
      split <;> simp_all
  | retry =>
      simp only [step, retryStep]
      split
      · simp_all
      · split
        · simp only [putPart, status]
          split <;> simp_all
        · split <;> simp_all

/-- Every finite interleaving of retry workers and competing writers is safe. -/
theorem every_schedule_safe (state : Transfer) (events : List Event)
    (safe : state.committed = true → state.fingerprintMatches = true) :
    (run state events).committed = true → (run state events).fingerprintMatches = true := by
  induction events generalizing state with
  | nil => exact safe
  | cons event rest ih =>
      apply ih
      exact step_preserves_commit_safety state event safe

theorem retryStep_advances (state : Transfer) (notCommitted : state.committed = false)
    (missing : state.stored < state.total) (blob : state.blobMatches = true) :
    (retryStep state).stored = state.stored + 1 := by
  simp [retryStep, notCommitted, missing, putPart, status, blob]

theorem retryFor_keeps_committed (fuel : Nat) (state : Transfer)
    (committed : state.committed = true) :
    (retryFor fuel state).committed = true := by
  induction fuel generalizing state with
  | zero => exact committed
  | succ fuel ih =>
      apply ih (retryStep state)
      simp [retryStep, committed]

theorem retryFor_commits_from (fuel : Nat) (state : Transfer)
    (distance : state.total = state.stored + fuel)
    (blob : state.blobMatches = true) (fingerprint : state.fingerprintMatches = true) :
    (retryFor (fuel + 1) state).committed = true := by
  induction fuel generalizing state with
  | zero =>
      have complete : state.stored = state.total := by omega
      by_cases done : state.committed = true
      · exact retryFor_keeps_committed _ state done
      · simp [retryFor, retryStep, done, complete, blob, fingerprint]
  | succ fuel ih =>
      by_cases done : state.committed = true
      · exact retryFor_keeps_committed _ state done
      · have missing : state.stored < state.total := by omega
        have nextDistance : (retryStep state).total = (retryStep state).stored + fuel := by
          simp [retryStep, done, missing, putPart, status, blob]
          omega
        have nextBlob : (retryStep state).blobMatches = true := by
          simp [retryStep, done, missing, putPart, status, blob]
        have nextFingerprint : (retryStep state).fingerprintMatches = true := by
          simp [retryStep, done, missing, putPart, status, blob, fingerprint]
        simpa [retryFor] using ih (retryStep state) nextDistance nextBlob nextFingerprint

theorem retryFor_commits (state : Transfer) (valid : state.stored ≤ state.total)
    (blob : state.blobMatches = true) (fingerprint : state.fingerprintMatches = true) :
    (retryFor (state.total - state.stored + 1) state).committed = true := by
  apply retryFor_commits_from (state.total - state.stored) state
  · omega
  · exact blob
  · exact fingerprint

/-- After any finite interleaving, if the transfer remains a valid matching
    partial, a finite fair retry suffix commits it. -/
theorem interrupted_transfer_eventually_commits (state : Transfer) (events : List Event)
    (valid : (run state events).stored ≤ (run state events).total)
    (blob : (run state events).blobMatches = true)
    (fingerprint : (run state events).fingerprintMatches = true) :
    (retryFor ((run state events).total - (run state events).stored + 1)
      (run state events)).committed = true :=
  retryFor_commits (run state events) valid blob fingerprint

theorem committed_tree_matches_announced_fingerprint (state : Transfer) (events : List Event)
    (initialSafe : state.committed = true → state.fingerprintMatches = true) :
    (run state events).committed = true → (run state events).fingerprintMatches = true :=
  every_schedule_safe state events initialSafe

theorem before_status_omitted_partial_and_retry_was_rejected :
    let interrupted : Transfer := ⟨2, 1, true, true, false⟩
    putPart interrupted (statusBefore interrupted) = interrupted := by decide

end SyrusModel.SourceTransfer
