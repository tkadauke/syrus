/-!
# A coworker background run persists each attempt's output and posts once

A `coworker_run` Workflow runs `Coworkers::RunStep` (possibly several attempts,
each a fresh Run), then `Coworkers::PostToChat`. If it fails,
`Coworkers::Workflow.after_fail` calls `PostToChat.post_failure!`.

The Workflow artifact `coworker_merge_state` records how the run's workspace
was finalized into the coworker's home branch. `PostToChat.finalize_once!`
reads it under the Workflow row lock: when present it is returned as is,
otherwise `ChatWorkspaceLifecycle#finalize_background!` runs and its outcome
is recorded. `RunStep#fail_persistence!` records `failed`, so that a later
failure post does not merge unverified output. `PostToChat.post_once!` posts
the chat message once, keyed on `coworker_chat_message_id`.

Production (F215): a failed attempt's `failed` record was replayed to the
automatic retry, which then failed without finalizing its own output. Since
the fix, `RunStep#persist_workspace!` forgets a `failed` record before
finalizing.

Proved here:
- every attempt that reaches persistence finalizes its own output, given the
  record any earlier failing attempt can leave (`retry_finalizes`,
  `failing_attempts_leave_retry_start`, `next_attempt_finalizes`); before the fix it did not
  (`before_retry_replays_failure`);
- an attempt that fails in persistence always leaves `failed`
  (`persistence_failure_records_failed`);
- the failure post never finalizes after a persistence failure
  (`post_failure_never_merges_after_failed`), and the success post reuses the
  attempt's outcome (`post_success_reuses_outcome`);
- the chat gets at most one message, whatever runs and in whatever order
  (`at_most_one_message`).
-/

namespace CoworkersModel
namespace BackgroundRunPersistence

/-- Outcomes of `finalize_background!` (and the recorded `failed`). -/
inductive Merge where
  | merged | pendingResolution | conflict | unavailable | failed
  deriving DecidableEq, Repr

def allMerges : List Merge := [.merged, .pendingResolution, .conflict, .unavailable, .failed]

structure S where
  /-- `coworker_merge_state`. -/
  record : Option Merge
  /-- Calls of `finalize_background!` so far. -/
  finalizes : Nat
  /-- Chat messages posted so far. -/
  messages : Nat
  /-- `coworker_chat_message_id` is set. -/
  messageId : Bool
  deriving DecidableEq, Repr

def init : S := ⟨none, 0, 0, false⟩

/-- `PostToChat.finalize_once!` when `finalize_background!` would return `o`. -/
def finalizeOnce (s : S) (o : Merge) : S × Merge :=
  match s.record with
  | some r => (s, r)
  | none => ({ s with record := some o, finalizes := s.finalizes + 1 }, o)

/-- `RunStep#fail_persistence!`. -/
def failPersistence (s : S) : S := { s with record := some .failed }

/-- `RunStep#forget_failed_attempt_merge_state!` (the F215 fix). -/
def forgetFailed (s : S) : S :=
  if s.record = some .failed then { s with record := none } else s

/-- Whether this attempt's claimed paths check out (`verify_claimed_paths!`). -/
abbrev ClaimsOk := Bool

/-- `RunStep#persist_workspace!`: returns the state and whether the step
succeeded. A push `GitError` is modelled as the outcome `failed`. -/
def persist (s : S) (o : Merge) (claimsOk : ClaimsOk) : S × Bool :=
  let (s', out) := finalizeOnce (forgetFailed s) o
  match out with
  | .merged => if claimsOk then (s', true) else (failPersistence s', false)
  | .pendingResolution => (s', true)
  | _ => (failPersistence s', false)

/-- `persist` before the fix: no forgetting. -/
def persistBefore (s : S) (o : Merge) (claimsOk : ClaimsOk) : S × Bool :=
  let (s', out) := finalizeOnce s o
  match out with
  | .merged => if claimsOk then (s', true) else (failPersistence s', false)
  | .pendingResolution => (s', true)
  | _ => (failPersistence s', false)

/-- `PostToChat.post_once!`. -/
def postOnce (s : S) : S :=
  if s.messageId then s else { s with messages := s.messages + 1, messageId := true }

/-- `PostToChat#call` (the success path). -/
def postSuccess (s : S) (o : Merge) : S :=
  let (s', out) := finalizeOnce s o
  if out = .pendingResolution then s' else postOnce s'

/-- `PostToChat.post_failure!`. -/
def postFailure (s : S) (o : Merge) : S := postOnce (finalizeOnce s o).1

/-! ## Each attempt finalizes its own output -/

theorem retry_finalizes (s : S) (o : Merge) (c : ClaimsOk)
    (h : s.record = none ∨ s.record = some .failed) :
    (persist s o c).1.finalizes = s.finalizes + 1 := by
  rcases h with h | h <;>
    cases o <;> cases c <;> simp [persist, forgetFailed, finalizeOnce, failPersistence, h]

/-- Production before the fix: a retry after a failed attempt finalized nothing. -/
theorem before_retry_replays_failure (s : S) (o : Merge) (c : ClaimsOk)
    (h : s.record = some .failed) :
    (persistBefore s o c).1.finalizes = s.finalizes ∧ (persistBefore s o c).2 = false := by
  cases o <;> cases c <;> simp [persistBefore, finalizeOnce, failPersistence, h]

theorem persistence_failure_records_failed (s : S) (o : Merge) (c : ClaimsOk)
    (hf : (persist s o c).2 = false) :
    (persist s o c).1.record = some .failed := by
  cases hr : s.record with
  | none => cases o <;> cases c <;> simp_all [persist, forgetFailed, finalizeOnce, failPersistence]
  | some r =>
    cases r <;> cases o <;> cases c <;> simp_all [persist, forgetFailed, finalizeOnce, failPersistence]

/-- One attempt of the run step: it fails before persisting (agent error),
or persists with an outcome and a claims verdict. -/
inductive Attempt where
  | failsEarly
  | persists (o : Merge) (claimsOk : ClaimsOk)

/-- Run a list of attempts that all failed, from the initial state. -/
def failingAttempts : List Attempt → S → S
  | [], s => s
  | .failsEarly :: rest, s => failingAttempts rest s
  | .persists o c :: rest, s => failingAttempts rest (persist s o c).1

/-- What every retry starts from, as long as no attempt has succeeded. -/
def RetryStart (s : S) : Prop := s.record = none ∨ s.record = some .failed

/-- Every attempt in the list fails. -/
def AllFail : List Attempt → S → Prop
  | [], _ => True
  | .failsEarly :: rest, s => AllFail rest s
  | .persists o c :: rest, s => (persist s o c).2 = false ∧ AllFail rest (persist s o c).1

/-- The real invariant: an attempt that fails leaves a state a retry may start
from, so the next attempt finalizes (`retry_finalizes`). -/
theorem failed_attempt_is_retry_start (s : S) (o : Merge) (c : ClaimsOk)
    (hf : (persist s o c).2 = false) : RetryStart (persist s o c).1 :=
  Or.inr (persistence_failure_records_failed s o c hf)

theorem init_is_retry_start : RetryStart init := Or.inl rfl

theorem failing_attempts_leave_retry_start (as : List Attempt) (s : S)
    (hs : RetryStart s) (h : AllFail as s) : RetryStart (failingAttempts as s) := by
  induction as generalizing s with
  | nil => exact hs
  | cons a rest ih =>
    cases a with
    | failsEarly => exact ih s hs h
    | persists o c =>
      obtain ⟨hf, hrest⟩ := h
      exact ih _ (failed_attempt_is_retry_start s o c hf) hrest

/-- The next attempt after any run of failures finalizes its own output. -/
theorem next_attempt_finalizes (as : List Attempt) (h : AllFail as init) (o : Merge) (c : ClaimsOk) :
    (persist (failingAttempts as init) o c).1.finalizes = (failingAttempts as init).finalizes + 1 :=
  retry_finalizes _ o c (failing_attempts_leave_retry_start as init init_is_retry_start h)


/-! ## The posts -/

theorem post_failure_never_merges_after_failed (s : S) (o : Merge)
    (h : s.record = some .failed) : (postFailure s o).finalizes = s.finalizes := by
  simp [postFailure, postOnce, finalizeOnce, h]
  split <;> rfl

theorem post_success_reuses_outcome (s : S) (o r : Merge)
    (h : s.record = some r) : (postSuccess s o).finalizes = s.finalizes := by
  simp [postSuccess, finalizeOnce, h]
  split
  · rfl
  · simp [postOnce]; split <;> rfl

/-- Any interleaving of the operations that touch the chat. -/
inductive Op where
  | persist (o : Merge) (c : ClaimsOk)
  | postSuccess (o : Merge)
  | postFailure (o : Merge)

def step (s : S) : Op → S
  | .persist o c => (persist s o c).1
  | .postSuccess o => postSuccess s o
  | .postFailure o => postFailure s o

def run (s : S) : List Op → S
  | [] => s
  | op :: rest => run (step s op) rest

/-- At most one message, and exactly when the message id is set. -/
def MessageInv (s : S) : Prop := (s.messageId = false ∧ s.messages = 0) ∨ (s.messageId = true ∧ s.messages = 1)

theorem postOnce_inv (s : S) (h : MessageInv s) : MessageInv (postOnce s) := by
  unfold postOnce
  rcases h with ⟨h1, h2⟩ | ⟨h1, h2⟩ <;> simp_all [MessageInv]

theorem finalizeOnce_messages (s : S) (o : Merge) :
    (finalizeOnce s o).1.messages = s.messages ∧ (finalizeOnce s o).1.messageId = s.messageId := by
  unfold finalizeOnce; split <;> simp

theorem step_inv (s : S) (op : Op) (h : MessageInv s) : MessageInv (step s op) := by
  cases op with
  | persist o c =>
    have hf := finalizeOnce_messages (forgetFailed s) o
    have hg : (forgetFailed s).messages = s.messages ∧ (forgetFailed s).messageId = s.messageId := by
      unfold forgetFailed; split <;> simp
    simp only [step, persist]
    rcases h with ⟨h1, h2⟩ | ⟨h1, h2⟩
    · left
      split <;> (try split) <;> simp_all [failPersistence]
    · right
      split <;> (try split) <;> simp_all [failPersistence]
  | postSuccess o =>
    have hf := finalizeOnce_messages s o
    simp only [step, postSuccess]
    split
    · rcases h with ⟨h1, h2⟩ | ⟨h1, h2⟩
      · left; exact ⟨hf.2.trans h1, hf.1.trans h2⟩
      · right; exact ⟨hf.2.trans h1, hf.1.trans h2⟩
    · apply postOnce_inv
      rcases h with ⟨h1, h2⟩ | ⟨h1, h2⟩
      · left; exact ⟨hf.2.trans h1, hf.1.trans h2⟩
      · right; exact ⟨hf.2.trans h1, hf.1.trans h2⟩
  | postFailure o =>
    have hf := finalizeOnce_messages s o
    simp only [step, postFailure]
    apply postOnce_inv
    rcases h with ⟨h1, h2⟩ | ⟨h1, h2⟩
    · left; exact ⟨hf.2.trans h1, hf.1.trans h2⟩
    · right; exact ⟨hf.2.trans h1, hf.1.trans h2⟩

theorem run_inv (s : S) (ops : List Op) (h : MessageInv s) : MessageInv (run s ops) := by
  induction ops generalizing s with
  | nil => exact h
  | cons op rest ih => exact ih _ (step_inv s op h)

theorem at_most_one_message (ops : List Op) : (run init ops).messages ≤ 1 := by
  rcases run_inv init ops (Or.inl ⟨rfl, rfl⟩) with ⟨_, h⟩ | ⟨_, h⟩ <;> omega

end BackgroundRunPersistence
end CoworkersModel
