/-!
# Deleted coworkers never act again and archived chats keep their identity

This models `BranchLifecycle#archive!` and its idle checks, the ordered
`OperationLock.with_many` protocol, message and mention delivery revalidation,
background-run admission, branch operations, and `ChatIdentityProvider`'s
archived snapshot.  A claimed delivery models the interval after a queue job
has loaded its coworker but before it acquires the operation lock; deletion may
commit in that interval, so the delivery must reload and stop.

Proved for every finite interleaving of one already-enqueued delivery, one
background run, one branch operation, and two deletion attempts:
- after deletion commits, delivery, run, and branch work cannot start as the
  deleted coworker (`all_interleavings_safe`);
- work already running finishes before deletion because it holds the lock or
  remains an idle-check blocker, while claimed work sees deletion and stops
  (`deleted_world_is_quiescent`);
- deletion is idempotent (`delete_idempotent`);
- the chat identity changes only from the live original snapshot to the
  archived original snapshot, never to another coworker's identity
  (`archived_identity_is_original`).

`before_claimed_delivery_posts_after_delete` is the stale-object
counterexample: without revalidation inside the lock, a delivery loaded before
deletion can post afterward.  Database/advisory-lock exclusion, durable queue
inspection, branch ref changes, and chat snapshot persistence are covered by
Ruby specs; this model treats each successful locked transition as atomic.
-/

namespace CoworkersModel
namespace DeletionSafety

inductive Phase where
  | queued | claimed | running | done | stopped
  deriving DecidableEq, Repr

inductive Identity where
  | original | archivedOriginal | anotherCoworker
  deriving DecidableEq, Repr

inductive Life where
  | active | deleted
  deriving DecidableEq, Repr

structure S where
  life : Life
  identity : Identity
  delivery : Phase
  background : Phase
  branch : Phase
  actedAfterDelete : Bool
  deleteCommits : Nat
  deriving DecidableEq, Repr

def initial : S :=
  { life := .active, identity := .original, delivery := .queued,
    background := .queued, branch := .queued, actedAfterDelete := false,
    deleteCommits := 0 }

def active (phase : Phase) : Bool := phase = .queued || phase = .running

/-- Deletion's locked idle check. A claimed queue item is no longer visible in
the durable queue, so it must revalidate after taking the lock. -/
def delete (s : S) : S :=
  if s.life = .deleted || active s.delivery || active s.background || s.branch = .running then s
  else { s with life := .deleted, identity := .archivedOriginal,
                     deleteCommits := s.deleteCommits + 1 }

def claimDelivery (s : S) : S :=
  if s.delivery = .queued then { s with delivery := .claimed } else s

/-- Fixed delivery: reload under the ordered sender/receiver locks. -/
def runDelivery (s : S) : S :=
  if s.delivery != .claimed then s
  else if s.life = .active then { s with delivery := .done }
  else { s with delivery := .stopped }

/-- Unsafe former shape: a claimed delivery used its pre-lock object. -/
def runDeliveryBefore (s : S) : S :=
  if s.delivery = .claimed then
    { s with delivery := .done, actedAfterDelete := decide (s.life = .deleted) || s.actedAfterDelete }
  else s

def startBackground (s : S) : S :=
  if s.background != .queued then s
  else if s.life = .active then { s with background := .running }
  else { s with background := .stopped }

def finishBackground (s : S) : S :=
  if s.background = .running then { s with background := .done } else s

def startBranch (s : S) : S :=
  if s.branch != .queued then s
  else if s.life = .active then { s with branch := .running }
  else { s with branch := .stopped }

def finishBranch (s : S) : S :=
  if s.branch = .running then { s with branch := .done } else s

inductive Op where
  | claimDelivery | runDelivery
  | startBackground | finishBackground
  | startBranch | finishBranch
  | deleteFirst | deleteSecond
  deriving DecidableEq, Repr

def step (s : S) : Op → S
  | .claimDelivery => claimDelivery s
  | .runDelivery => runDelivery s
  | .startBackground => startBackground s
  | .finishBackground => finishBackground s
  | .startBranch => startBranch s
  | .finishBranch => finishBranch s
  | .deleteFirst => delete s
  | .deleteSecond => delete s

def run (s : S) : List Op → S
  | [] => s
  | op :: rest => run (step s op) rest

def Safe (s : S) : Prop :=
  s.actedAfterDelete = false ∧
  s.identity = (if s.life = .active then .original else .archivedOriginal) ∧
  (s.life = .deleted → s.delivery != .running ∧ s.background != .running ∧ s.branch != .running)

theorem initial_safe : Safe initial := by simp [Safe, initial]

theorem step_safe (s : S) (op : Op) (h : Safe s) : Safe (step s op) := by
  rcases h with ⟨hacted, hidentity, hquiet⟩
  cases hlife : s.life <;> cases op <;>
    simp only [step] <;>
    simp_all [Safe, claimDelivery, runDelivery, startBackground,
      finishBackground, startBranch, finishBranch, delete, active] <;>
    split <;> simp_all

theorem run_safe (s : S) (ops : List Op) (h : Safe s) : Safe (run s ops) := by
  induction ops generalizing s with
  | nil => simpa [run] using h
  | cons op rest ih =>
      simp only [run]
      exact ih (step s op) (step_safe s op h)

theorem all_interleavings_safe (ops : List Op) : Safe (run initial ops) :=
  run_safe initial ops initial_safe

theorem delete_idempotent (s : S) : delete (delete s) = delete s := by
  simp only [delete]
  split <;> simp_all

theorem deleted_world_is_quiescent (ops : List Op)
    (hdeleted : (run initial ops).life = .deleted) :
    (run initial ops).delivery != .running ∧
    (run initial ops).background != .running ∧
    (run initial ops).branch != .running :=
  (all_interleavings_safe ops).2.2 hdeleted

theorem archived_identity_is_original (ops : List Op)
    (hdeleted : (run initial ops).life = .deleted) :
    (run initial ops).identity = .archivedOriginal := by
  simpa [hdeleted] using (all_interleavings_safe ops).2.1

theorem before_claimed_delivery_posts_after_delete :
    let claimed := claimDelivery { initial with background := .done, branch := .done }
    let deleted := delete claimed
    deleted.life = .deleted ∧ (runDeliveryBefore deleted).actedAfterDelete = true := by
  decide

end DeletionSafety
end CoworkersModel
