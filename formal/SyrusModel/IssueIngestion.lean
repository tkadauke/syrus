/-!
# One Job per labelled issue, even when polls overlap (F224)

`InputSources::Github` reads the repository's existing Jobs once
(`latest_jobs_by_issue_number`), then `ingest`s each issue: an issue with a
prior Job is deduped, a new one gets `Job.create!`. Polls of one repository
are kept apart only by `limits_concurrency`, whose semaphore expires (Solid
Queue's default period); a long poll can run beside the next. Each read its
snapshot before the other created, so both created a Job for the same issue
(`before_duplicates`). `jobs (repository_id, issue_number, state)` is not
unique, so nothing in the database stopped it.

Now `create_issue_job_once` re-checks for a Job under the repository row lock
before creating. Proved over every interleaving of two polls: at most one Job
(`at_most_one_job`), and a new issue still gets one (`issue_gets_a_job`).
-/

namespace SyrusModel
namespace IssueIngestion

/-- A poll's two events: read the snapshot, then create (or not). -/
inductive Ev where
  | snapshot (p : Fin 2)
  | create (p : Fin 2)
  deriving DecidableEq, Repr

structure S where
  jobs : Nat
  /-- What each poll's snapshot saw (`none` before it read). -/
  seen : Fin 2 → Option Nat

def init : S := ⟨0, fun _ => none⟩

def setSeen (f : Fin 2 → Option Nat) (p : Fin 2) (v : Nat) : Fin 2 → Option Nat :=
  fun q => if q = p then some v else f q

/-- `locked`: the create re-checks the live count under the lock (now);
otherwise it trusts the snapshot (before). -/
def step (locked : Bool) (s : S) : Ev → S
  | .snapshot p => { s with seen := setSeen s.seen p s.jobs }
  | .create p =>
    match s.seen p with
    | none => s
    | some snap =>
      let isNew := if locked then s.jobs == 0 else snap == 0
      if isNew then { s with jobs := s.jobs + 1 } else s

def run (locked : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run locked (step locked s e) es

/-- Every interleaving of the two polls, each snapshotting before it creates. -/
def interleavings : List (List Ev) :=
  let a : List Ev := [.snapshot 0, .create 0]
  let b : List Ev := [.snapshot 1, .create 1]
  let rec merge : List Ev → List Ev → List (List Ev)
    | [], ys => [ys]
    | xs, [] => [xs]
    | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)
  merge a b

theorem six_interleavings : interleavings.length = 6 := by native_decide

theorem at_most_one_job : interleavings.all (fun es => (run true init es).jobs ≤ 1) = true := by native_decide

theorem issue_gets_a_job : interleavings.all (fun es => (run true init es).jobs = 1) = true := by native_decide

theorem before_duplicates : interleavings.any (fun es => (run false init es).jobs = 2) = true := by native_decide

end IssueIngestion
end SyrusModel
