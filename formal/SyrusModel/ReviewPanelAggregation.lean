/-!
# Review-panel aggregation preserves every committed writer

Review votes live together in one Workflow artifact value. Submission,
skipping, dispatcher stamping, outcome overrides, and collection all perform a
read/modify/write of that value while holding the Workflow row lock. The lock
makes each writer one atomic `apply` step, so an arbitrary schedule is a list
of serial steps.

The model abstracts entries to predicates over vote ids and gives collection
explicit aggregate vote and override snapshots. Payload fields, consensus
arithmetic, and database failures are outside the domain: they do not alter
membership in those snapshots and are covered by the mirrored Ruby methods'
ordinary specs. Collection is enabled only after the panel-member dependency
chain has completed, so all relevant submitted member votes precede it.
Overrides considered here are those `ReviewVerdict.apply!` has applied when
the collector takes its locked snapshot; an override recorded later belongs
to a later collector run.
-/

namespace SyrusModel
namespace ReviewPanelAggregation

structure Artifact where
  votes : Nat → Bool
  stamps : Nat → Bool
  overrides : Nat → Bool
  aggregateVotes : Nat → Bool
  aggregateOverrides : Nat → Bool

inductive Writer where
  | submit (id : Nat)
  | skip (id : Nat)
  | stamp (id : Nat)
  | override (id : Nat)
  | collect

def set (values : Nat → Bool) (id : Nat) : Nat → Bool :=
  fun candidate => id == candidate || values candidate

def apply : Artifact → Writer → Artifact
  | artifact, .submit id => { artifact with votes := set artifact.votes id }
  | artifact, .skip id => { artifact with votes := set artifact.votes id }
  | artifact, .stamp id => { artifact with stamps := set artifact.stamps id }
  | artifact, .override id => { artifact with overrides := set artifact.overrides id }
  | artifact, .collect => {
      artifact with
      aggregateVotes := artifact.votes
      aggregateOverrides := artifact.overrides
    }

def run : Artifact → List Writer → Artifact
  | artifact, [] => artifact
  | artifact, writer :: rest => run (apply artifact writer) rest

def submittedBy : List Writer → Nat → Bool
  | [], _ => false
  | .submit writerId :: rest, id => writerId == id || submittedBy rest id
  | .skip writerId :: rest, id => writerId == id || submittedBy rest id
  | _ :: rest, id => submittedBy rest id

def overriddenBy : List Writer → Nat → Bool
  | [], _ => false
  | .override writerId :: rest, id => writerId == id || overriddenBy rest id
  | _ :: rest, id => overriddenBy rest id

/-- Source votes are monotone across every finite atomic writer schedule. -/
theorem submitted_survives_schedule (initial : Artifact) (schedule : List Writer) (id : Nat) :
    (run initial schedule).votes id = (initial.votes id || submittedBy schedule id) := by
  induction schedule generalizing initial with
  | nil => simp [run, submittedBy]
  | cons writer rest ih =>
    cases writer <;> simp [run, apply, set, submittedBy, ih, Bool.or_assoc,
      Bool.or_left_comm, Bool.or_comm]

/-- Applied overrides are monotone across every finite atomic writer schedule. -/
theorem override_survives_schedule (initial : Artifact) (schedule : List Writer) (id : Nat) :
    (run initial schedule).overrides id = (initial.overrides id || overriddenBy schedule id) := by
  induction schedule generalizing initial with
  | nil => simp [run, overriddenBy]
  | cons writer rest ih =>
    cases writer <;> simp [run, apply, set, overriddenBy, ih, Bool.or_assoc,
      Bool.or_left_comm, Bool.or_comm]

/--
Every vote submitted or skipped before the dependency-enabled collection step
is present in that collection's aggregate, for every finite preceding schedule.
-/
theorem submitted_reaches_aggregate (initial : Artifact) (schedule : List Writer) (id : Nat) :
    (apply (run initial schedule) .collect).aggregateVotes id =
      (initial.votes id || submittedBy schedule id) := by
  simp [apply, submitted_survives_schedule]

/--
Every override applied before the collection snapshot is attached to that
aggregate, for every finite preceding schedule.
-/
theorem applied_override_reaches_aggregate (initial : Artifact) (schedule : List Writer) (id : Nat) :
    (apply (run initial schedule) .collect).aggregateOverrides id =
      (initial.overrides id || overriddenBy schedule id) := by
  simp [apply, override_survives_schedule]

/-- Before the lock, an override's stale write can replace a submitted vote. -/
theorem before_lock_loses_vote :
    let initial : Artifact := {
      votes := fun id => id == 1
      stamps := fun _ => false
      overrides := fun _ => false
      aggregateVotes := fun _ => false
      aggregateOverrides := fun _ => false
    }
    let submissionWrite := apply initial (.submit 2)
    let staleOverrideWrite := apply initial (.override 1)
    submissionWrite.votes 2 = true ∧ staleOverrideWrite.votes 2 = false := by decide

end ReviewPanelAggregation
end SyrusModel
