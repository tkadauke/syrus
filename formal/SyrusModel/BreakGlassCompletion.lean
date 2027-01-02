/-!
A single decision under the Job fence, after scope and lock checks.
The six checks are observations of the graph. Inspection exceptions and
previously recorded violations count as invalid. Journal ids are ordered
by persistence. Inverse errors include refused conditional ref writes,
conflicting REST fields and database failures. The model assumes the hold
commits and the graph stays fenced.
Ownership inverses are admitted only without active children, as
checked by BreakGlassEffects.ownerSafe before retirement or cancellation.
It excludes queue delivery, process termination and other callbacks.
-/
namespace SyrusModel.BreakGlass

/-- A normal operator retry uses the reviewed source lease, without
    entering the break-glass inverse journal or rebasing on lease failure. -/
def retryWrite (sameTarget ancestor leaseAccepted : Bool) :=
  sameTarget && ancestor && leaseAccepted

theorem retry_moved_remote (target ancestor : Bool) :
    retryWrite target ancestor false = false := by simp [retryWrite]

/-- An up-to-date publication produces no inverse, even if the observed
    old tip differed. A leased write must actually change the ref. -/
def journalPush (leaseAccepted changed : Bool) : Bool := leaseAccepted && changed

theorem no_replay_for_noop (accepted : Bool) : journalPush accepted false = false := by
  simp [journalPush]

/-- REST replay assumes no intervening write between the fresh comparison
    and the request. Ref updates instead compare inside the provider. -/
def restoreFields {α : Type} [DecidableEq α] (expected : Option α) (current : α) : Bool :=
  decide (expected = some current)

theorem refuse_conflict {α : Type} [DecidableEq α] (expected : Option α) (current : α)
    (different : expected ≠ some current) : restoreFields expected current = false := by
  simp [restoreFields, different]

/-- A partial label mutation is reversible only if its observed result
    agrees with the requested change to the original set. Inputs are
    canonicalized by the broker before comparison. -/
def labelEvidence (predicted observed : List String) : Option (List String) :=
  if predicted = observed then some observed else none

theorem ambiguous_labels_refused (predicted observed current : List String)
    (conflict : predicted ≠ observed) :
    restoreFields (labelEvidence predicted observed) current = false := by
  simp [restoreFields, labelEvidence, conflict]

structure Validation where
  legalPairs : Bool
  runningHoldsLocks : Bool
  kernelClean : Bool
  terminalCleanup : Bool
  reviewHead : Bool
  terminalJobIdle : Bool

def Validation.valid (v : Validation) : Bool :=
  v.legalPairs && v.runningHoldsLocks && v.kernelClean && v.terminalCleanup &&
    v.reviewHead && v.terminalJobIdle

inductive Outcome where
  | reconcile
  | held (attempted : List Nat) (complete : Bool)
  deriving DecidableEq

/-- Journal ids arrive in commit order. Remote refusals are recorded and
    keep the Job held even when only part of the undo succeeded. -/
def finish (v : Validation) (success : Bool) (journal failed : List Nat) : Outcome :=
  if success && v.valid then .reconcile else .held journal.reverse failed.isEmpty

theorem revalidated_or_reverted (v : Validation) (success : Bool) (journal failed : List Nat) :
    (finish v success journal failed = .reconcile ∧ success = true ∧ v.valid = true) ∨
    (finish v success journal failed = .held journal.reverse failed.isEmpty ∧
      (success = false ∨ v.valid = false)) := by
  cases success <;> cases h : v.valid <;> simp [finish, h]

/-- A transition compares locked reads before and after all saves. Each
    changed column is restored from the first read. The fixed projection
    also records state and may include unchanged fields. Column ranges over
    persisted subject fields except updated_at and entity_revision, which
    track write order. Restoring via update_all bypasses before_save,
    so Ruby stamps the next revision explicitly on revisioned records.
    Values include null and assume lossless serialization and SQL writes.
    Break-glass transitions skip immediate workspace teardown because
    deletion has no row inverse. Ordinary cleanup, logging on cleanup errors,
    later pruning and related-row callbacks are outside this row-level lemma.
    For cancellation, the parent Job state is a separate column read under
    the lineage lock. Its original value is included only when changed.
    Owner, intent, lock, question and descendant rows use fixed projections.
    Replay assumes their identities remain in scope. A missing row causes
    an inverse error and rolls back that entry's savepoint. -/
theorem transition_projection_restores {Column Value : Type} [DecidableEq Value]
    (before after : Column → Value) (fixed : Column → Bool) :
    (fun c => if fixed c || decide (before c ≠ after c) then before c else after c) = before := by
  funext c
  by_cases h : before c = after c <;> simp [h]

/-- An entry's inverse is correct for the state immediately before the write.
    The state abstracts the journaled columns (including approval evidence,
    blockers, deduplication and locks) and remote values. Projection completeness
    is an assumption checked separately by Ruby regression examples. Refusals instead yield an incomplete held outcome. -/
structure Effect (α : Type) where
  write : α → α
  undo : α → α

def journalValid {α : Type} : List (Effect α) → α → Prop
  | [], _ => True
  | e :: es, s => e.undo (e.write s) = s ∧ journalValid es (e.write s)

theorem reverse_replay_restores {α : Type} (journal : List (Effect α)) (initial : α)
    (valid : journalValid journal initial) :
    journal.reverse.foldl (fun s e => e.undo s)
      (journal.foldl (fun s e => e.write s) initial) = initial := by
  induction journal generalizing initial with
  | nil => rfl
  | cons e es ih =>
    simp only [journalValid] at valid
    simp only [List.reverse_cons, List.foldl_append, List.foldl_cons, List.foldl_nil]
    rw [ih _ valid.2, valid.1]

/-- Only the latest Workflow can supply a typed failure. It uses the unspent prefix before break-glass. Without a
    ladder the ordinary applicable repairs must still be checked. Explicit
    reconfirmation after a held repair starts at the terminal decision. -/
def alternatives (typed current : Bool) (used : Nat) (ladder ordinary : List Bool) : List Bool :=
  if typed && current then ladder.drop used else ordinary

def offer (pending typed current : Bool) (used : Nat) (ladder ordinary : List Bool) : Bool :=
  !pending && !((alternatives typed current used ladder ordinary).any id)

def mayLaunch (confirmed pending typed current : Bool) (used : Nat) (ladder ordinary : List Bool) : Bool :=
  confirmed && offer pending typed current used ladder ordinary

theorem terminal_rung (pending typed current : Bool) (used : Nat) (ladder ordinary : List Bool) :
    mayLaunch false pending typed current used ladder ordinary = false ∧
    (mayLaunch true pending typed current used ladder ordinary = true →
      pending = false ∧ ∀ b ∈ alternatives typed current used ladder ordinary, b = false) := by
  simp [mayLaunch, offer]

theorem no_ladder_guard (pending current : Bool) (used : Nat) (ladder ordinary : List Bool)
    (available : true ∈ ordinary) : offer pending false current used ladder ordinary = false := by
  simp [offer, alternatives, available]

theorem superseded_guard (pending typed : Bool) (used : Nat) (ladder ordinary : List Bool)
    (available : true ∈ ordinary) : offer pending typed false used ladder ordinary = false := by
  simp [offer, alternatives, available]

end SyrusModel.BreakGlass
