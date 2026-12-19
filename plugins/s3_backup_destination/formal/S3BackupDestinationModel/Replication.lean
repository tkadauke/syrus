/-!
# An S3 copy is recorded verified only after completion and read-back

`Subscriber.replicate` pins the local backup, streams parts through
`Destination.upload`, completes the multipart upload, reads the resulting
object through `Destination.verify`, compares its checksum, and only then
records `verified`. Rescue records `failed`; ensure releases a still-owned
lease. The local-backups provider accepts either record only while the caller
owns the lease token. We model that provider contract as an assumption rather
than mirroring another plugin.

The transition system has two replicators and arbitrary finite traces. A
failure or lease loss can happen at every active phase, and either replicator
may race to pin after the lease becomes free. Proved over every trace: a
`verified` record names a replicator whose multipart upload completed and
whose full read-back matched; a stale replicator cannot record after losing
its lease; and an ordinary failure while the lease is owned leaves `failed`,
not `uploading`. Cleanup after actual lease loss is the local-backups abandoned
replication sweep's liveness property, outside this model.

`before_verified_without_readback` exhibits the unsafe ordering in which the
record was written immediately after completion.
-/

namespace S3BackupDestinationModel
namespace Replication

inductive Replicator where
  | first | second
  deriving DecidableEq, Repr

inductive Phase where
  | idle | leased | parts | completed | readBack | matched | finished | failed | lost
  deriving DecidableEq, Repr

inductive Record where
  | none | uploading (replicator : Replicator) | failed | verified (replicator : Replicator)
  deriving DecidableEq, Repr

structure World where
  owner : Option Replicator
  phase : Replicator → Phase
  uploadCompleted : Replicator → Bool
  readBackMatched : Replicator → Bool
  record : Record

def initial : World :=
  { owner := none, phase := fun _ => .idle, uploadCompleted := fun _ => false,
    readBackMatched := fun _ => false, record := .none }

inductive Action where
  | pin (r : Replicator)
  | uploadPart (r : Replicator)
  | complete (r : Replicator)
  | readBack (r : Replicator) (isMatch : Bool)
  | recordVerified (r : Replicator)
  | fail (r : Replicator)
  | loseLease (r : Replicator)

def owns (w : World) (r : Replicator) : Bool := w.owner == some r

def activePhase : Phase → Bool
  | .leased | .parts | .completed | .readBack | .matched => true
  | _ => false

def verifiedRecord : Record → Bool
  | .verified _ => true
  | _ => false

def setFor {α : Type} (f : Replicator → α) (target : Replicator) (value : α) :
    Replicator → α :=
  fun r => if r = target then value else f r

def step (w : World) : Action → World
  | .pin r =>
      if w.owner.isNone && !verifiedRecord w.record then
        { w with owner := some r
                 phase := setFor w.phase r Phase.leased
                 uploadCompleted := setFor w.uploadCompleted r false
                 readBackMatched := setFor w.readBackMatched r false
                 record := Record.uploading r }
      else w
  | .uploadPart r =>
      if owns w r && activePhase (w.phase r) then
        { w with phase := setFor w.phase r Phase.parts }
      else w
  | .complete r =>
      if owns w r && (w.phase r == .leased || w.phase r == .parts) then
        { w with phase := setFor w.phase r Phase.completed
                 uploadCompleted := setFor w.uploadCompleted r true }
      else w
  | .readBack r isMatch =>
      if owns w r && w.phase r == .completed then
        { w with phase := setFor w.phase r (if isMatch then Phase.matched else Phase.readBack)
                 readBackMatched := setFor w.readBackMatched r isMatch }
      else w
  | .recordVerified r =>
      if owns w r && w.phase r == .matched && w.uploadCompleted r && w.readBackMatched r then
        { w with owner := none
                 phase := setFor w.phase r Phase.finished
                 record := Record.verified r }
      else w
  | .fail r =>
      if owns w r && activePhase (w.phase r) then
        { w with owner := none
                 phase := setFor w.phase r Phase.failed
                 record := Record.failed }
      else w
  | .loseLease r =>
      if owns w r then
        { w with owner := none
                 phase := setFor w.phase r Phase.lost }
      else w

def run : List Action → World := List.foldl step initial

def Safe (w : World) : Prop :=
  ∀ r, w.record = .verified r →
    w.uploadCompleted r = true ∧ w.readBackMatched r = true ∧ w.owner = none

theorem initial_safe : Safe initial := by
  intro r h
  cases h

theorem step_safe (w : World) (a : Action) (h : Safe w) : Safe (step w a) := by
  intro r hr
  cases a <;> simp only [step] at hr ⊢
  all_goals repeat' first | split at hr <;> simp_all [Safe, owns, activePhase, verifiedRecord]

/-- Folding safe steps over an arbitrary suffix preserves the invariant. -/
theorem fold_safe (trace : List Action) (w : World) (h : Safe w) :
    Safe (trace.foldl step w) := by
  induction trace generalizing w with
  | nil => exact h
  | cons a tail ih => exact ih (step w a) (step_safe w a h)

/-- Every interleaving of the two replicators preserves the ordering. -/
theorem recorded_only_after_completed_and_matched (trace : List Action) : Safe (run trace) := by
  exact fold_safe trace initial initial_safe

/-- The lease-token check makes a stale terminal write a no-op. -/
theorem lost_lease_never_records (w : World) (r : Replicator) (h : w.owner ≠ some r) :
    step w (.recordVerified r) = w := by
  simp [step, owns, h]

/-- Rescue plus ensure records failure and clears an owned lease at any active phase. -/
theorem failure_is_not_left_uploading (w : World) (r : Replicator)
    (ho : w.owner = some r) (ha : activePhase (w.phase r) = true) :
    (step w (.fail r)).record = .failed ∧ (step w (.fail r)).owner = none := by
  simp [step, owns, ho, ha]

/-- Unsafe former ordering: completion alone was enough to claim verification. -/
def stepBefore (w : World) (a : Action) : World :=
  match a with
  | .recordVerified r =>
      if owns w r && w.uploadCompleted r then { w with record := .verified r } else w
  | other => step w other

theorem before_verified_without_readback :
    let completed := step (step initial (.pin .first)) (.complete .first)
    (stepBefore completed (.recordVerified .first)).record = .verified .first ∧
      completed.readBackMatched .first = false := by
  decide

end Replication
end S3BackupDestinationModel
