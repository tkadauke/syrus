/-!
# Coworker review memory is persisted before a review succeeds

This models `Coworkers::ReviewMemoryLifecycle.prepare!`, `update!`, and
`persist!`; `Coworkers::ReviewContext#tombstone!` and
`.retention_candidates`; and the success gate in
`Steps::AdversarialReview#verify_reviewer_side_effects!`. Both direct coworker
submission and reviewer-target contribution reach the same persistence gate,
so `complete` models both. A retry is another `complete` transition over the
same context; the proofs quantify over every finite sequence of attempts.

Proved here:
- a successful review has a persisted context, including after any retries
  (`success_has_persisted_memory`, `retries_preserve_success_property`);
- update, persistence, and retention never move a tombstoned context
  (`tombstone_absorbing`, `tombstoned_run_absorbing`);
- retention cannot tombstone a context belonging to a running review
  (`retention_preserves_running`).

The paired counterexamples show the bugs possible without the persistence
gate and without the terminal-Run retention filter. Filesystem and database
effects are covered by Ruby specs rather than a pure conformance fixture.
-/

namespace CoworkersModel
namespace ReviewMemoryLifecycle

inductive ContextState where
  | prepared | persisted | failed | tombstoned
  deriving DecidableEq, Repr

inductive ReviewState where
  | running | succeeded | failed
  deriving DecidableEq, Repr

structure S where
  context : ContextState
  review : ReviewState
  deriving DecidableEq, Repr

def prepare : S := ⟨.prepared, .running⟩

/-- `update!` changes files, not lifecycle state, and rejects tombstones. -/
def update (s : S) : S × Bool :=
  if s.context = .tombstoned then (s, false) else (s, true)

/-- `persist!`, including its failure rescue. Tombstones are terminal. -/
def persist (s : S) (ok : Bool) : S × Bool :=
  match s.context with
  | .tombstoned => (s, false)
  | .persisted => (s, true)
  | _ => if ok then ({ s with context := .persisted }, true)
         else ({ s with context := .failed }, false)

/-- Submission plus the post-agent side-effect gate. -/
def complete (s : S) (persistenceOk : Bool) : S :=
  let (s', persisted) := persist { s with review := .running } persistenceOk
  { s' with review := if persisted then .succeeded else .failed }

/-- The old unsafe shape: success did not depend on persistence. -/
def completeBefore (s : S) (persistenceOk : Bool) : S :=
  let s' := (persist s persistenceOk).1
  { s' with review := .succeeded }

def tombstone (s : S) : S := { s with context := .tombstoned }

/-- The fixed `retention_candidates`: only terminal reviews are eligible. -/
def retain (s : S) : S :=
  if s.review = .running ∨ s.context = .tombstoned then s else tombstone s

/-- The old scope excluded tombstones but included running Runs. -/
def retainBefore (s : S) : S :=
  if s.context = .tombstoned then s else tombstone s

theorem before_success_without_memory :
    (completeBefore prepare false).review = .succeeded ∧
    (completeBefore prepare false).context = .failed := by decide

theorem before_retention_tombstones_running :
    (retainBefore prepare).review = .running ∧
    (retainBefore prepare).context = .tombstoned := by decide

theorem success_has_persisted_memory (s : S) (ok : Bool)
    (h : (complete s ok).review = .succeeded) :
    (complete s ok).context = .persisted := by
  cases hctx : s.context <;> cases ok <;>
    simp_all [complete, persist]

def retry (s : S) : List Bool → S
  | [] => s
  | outcome :: rest => retry (complete s outcome) rest

theorem retries_preserve_success_property (first : Bool) (rest : List Bool) (s : S)
    (h : (retry s (first :: rest)).review = .succeeded) :
    (retry s (first :: rest)).context = .persisted := by
  induction rest generalizing s first with
  | nil => exact success_has_persisted_memory s first h
  | cons next tail ih => exact ih next (complete s first) h

theorem update_tombstoned (s : S) (h : s.context = .tombstoned) :
    (update s).1 = s := by simp [update, h]

theorem persist_tombstoned (s : S) (ok : Bool) (h : s.context = .tombstoned) :
    (persist s ok).1 = s := by cases ok <;> simp [persist, h]

theorem retain_tombstoned (s : S) (h : s.context = .tombstoned) :
    retain s = s := by simp [retain, h]

theorem tombstone_absorbing (s : S) (ok : Bool) :
    (update (tombstone s)).1.context = .tombstoned ∧
    (persist (tombstone s) ok).1.context = .tombstoned ∧
    (retain (tombstone s)).context = .tombstoned := by
  cases ok <;> simp [update, persist, retain, tombstone]

inductive Op where
  | update | persist (ok : Bool) | retain | tombstone

def step (s : S) : Op → S
  | .update => (update s).1
  | .persist ok => (persist s ok).1
  | .retain => retain s
  | .tombstone => tombstone s

def run (s : S) : List Op → S
  | [] => s
  | op :: rest => run (step s op) rest

theorem step_tombstoned (s : S) (op : Op) (h : s.context = .tombstoned) :
    (step s op).context = .tombstoned := by
  cases op <;> simp_all [step, update, persist, retain, tombstone]

theorem tombstoned_run_absorbing (ops : List Op) (s : S)
    (h : s.context = .tombstoned) : (run s ops).context = .tombstoned := by
  induction ops generalizing s with
  | nil => simpa [run] using h
  | cons op rest ih => exact ih _ (step_tombstoned s op h)

theorem retention_preserves_running (s : S) (h : s.review = .running) :
    retain s = s := by simp [retain, h]

end ReviewMemoryLifecycle
end CoworkersModel
