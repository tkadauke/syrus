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
passed, while pre-write `Tampered` and `LimitExceeded` paths make no durable
progress.
The `final: true` digest check and `.part` rename are represented by reaching
`stored = total` only when `blobMatches` is true. Manifest-part persistence is
omitted because it occurs after blob delivery and is replaced on every retry.
`commit`'s manifest validation, missing-blob checks, installation, and cleanup
are represented by the guarded `committed := true` transition. A final digest
mismatch deletes the Ruby partial, but is outside the theorem's explicit
`blobMatches` premise; manifest and fingerprint failures likewise cannot reach
the guarded commit and their cleanup is abstracted. The announced fingerprint
comparison is `fingerprintMatches`. Filesystem, transport, deadline, and
source-mutation failures are outside liveness. Fairness is represented
explicitly by requiring every finite schedule to contain enough successful
retry events to send the initially missing chunks and commit; competing writers
may occur anywhere.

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

/-- Retry events are the fairness witnesses; writer events may appear anywhere. -/
def retryCount : List Event → Nat
  | [] => 0
  | .retry :: events => retryCount events + 1
  | .writer _ :: events => retryCount events

/-- Missing chunks plus the final commit action; zero exactly after commit. -/
def remaining (state : Transfer) : Nat :=
  if state.committed then 0 else state.total - state.stored + 1

/-- Repeating retry is used by the executable conformance oracle. -/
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

theorem run_keeps_committed (state : Transfer) (events : List Event)
    (committed : state.committed = true) : (run state events).committed = true := by
  induction events generalizing state with
  | nil => exact committed
  | cons event rest ih =>
      apply ih (step state event)
      cases event with
      | retry => simp [step, retryStep, committed]
      | writer offset =>
          simp only [step, putPart]
          split <;> simp_all

theorem step_preserves_domain (state : Transfer) (event : Event)
    (valid : state.stored ≤ state.total)
    (blob : state.blobMatches = true)
    (fingerprint : state.fingerprintMatches = true) :
    (step state event).stored ≤ (step state event).total ∧
      (step state event).blobMatches = true ∧
      (step state event).fingerprintMatches = true := by
  cases event with
  | writer offset =>
      simp only [step, putPart]
      split
      · simp_all; omega
      · simp_all
  | retry =>
      by_cases committed : state.committed = true
      · simp [step, retryStep, committed, valid, blob, fingerprint]
      · have notCommitted : state.committed = false := by
          cases h : state.committed <;> simp_all
        by_cases missing : state.stored < state.total
        · simp [step, retryStep, notCommitted, missing, putPart, status, blob, fingerprint]
          omega
        · have complete : state.stored = state.total := by omega
          simp [step, retryStep, notCommitted, complete, blob, fingerprint]

theorem writer_remaining_le (state : Transfer) (offset : Nat) :
    remaining (putPart state offset) ≤ remaining state := by
  by_cases accepted : offset = state.stored ∧ state.stored < state.total ∧ state.blobMatches = true
  · cases committed : state.committed <;> simp [putPart, accepted, remaining, committed] <;> omega
  · simp [putPart, accepted]

theorem retry_remaining (state : Transfer)
    (valid : state.stored ≤ state.total)
    (notCommitted : state.committed = false)
    (blob : state.blobMatches = true)
    (fingerprint : state.fingerprintMatches = true) :
    remaining (retryStep state) + 1 = remaining state := by
  by_cases missing : state.stored < state.total
  · simp [remaining, retryStep, notCommitted, missing, putPart, status, blob]
    omega
  · have complete : state.stored = state.total := by omega
    simp [remaining, retryStep, notCommitted, complete, blob, fingerprint]

/-- Every fair finite schedule commits, regardless of how retry workers and
    competing writers interleave. Fairness is explicit and unbounded: the
    schedule contains at least the initial number of missing chunks plus one
    retry event for commit. Writer events may occur at any positions and with
    arbitrary offsets. -/
theorem every_fair_schedule_commits (state : Transfer) (events : List Event)
    (valid : state.stored ≤ state.total)
    (blob : state.blobMatches = true)
    (fingerprint : state.fingerprintMatches = true)
    (fair : remaining state ≤ retryCount events) :
    (run state events).committed = true := by
  induction events generalizing state with
  | nil =>
      simp [retryCount, remaining] at fair
      by_cases committed : state.committed = true
      · exact committed
      · simp [committed] at fair
  | cons event rest ih =>
      cases event with
      | retry =>
          by_cases committed : state.committed = true
          · apply run_keeps_committed (retryStep state) rest
            simp [retryStep, committed]
          · have domain := step_preserves_domain state .retry valid blob fingerprint
            have notCommitted : state.committed = false := by
              cases h : state.committed <;> simp_all
            apply ih (retryStep state) domain.1 domain.2.1 domain.2.2
            simp only [retryCount] at fair
            have decreased := retry_remaining state valid notCommitted blob fingerprint
            omega
      | writer offset =>
          have domain := step_preserves_domain state (.writer offset) valid blob fingerprint
          apply ih (putPart state offset) domain.1 domain.2.1 domain.2.2
          simp only [retryCount] at fair
          exact Nat.le_trans (writer_remaining_le state offset) fair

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

/-- A retry after interruption commits under every fair writer/retry schedule. -/
theorem interrupted_transfer_eventually_commits (state : Transfer) (events : List Event)
    (valid : state.stored ≤ state.total)
    (blob : state.blobMatches = true)
    (fingerprint : state.fingerprintMatches = true)
    (fair : remaining state ≤ retryCount events) :
    (run state events).committed = true :=
  every_fair_schedule_commits state events valid blob fingerprint fair

theorem committed_tree_matches_announced_fingerprint (state : Transfer) (events : List Event)
    (initialSafe : state.committed = true → state.fingerprintMatches = true) :
    (run state events).committed = true → (run state events).fingerprintMatches = true :=
  every_schedule_safe state events initialSafe

theorem before_status_omitted_partial_and_retry_was_rejected :
    let interrupted : Transfer := ⟨2, 1, true, true, false⟩
    putPart interrupted (statusBefore interrupted) = interrupted := by decide

end SyrusModel.SourceTransfer
