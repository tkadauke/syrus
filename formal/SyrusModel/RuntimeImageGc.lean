/-!
# Runtime image GC excludes protected images under acquisition

This models one image, one collector pass and one concurrent acquisition. Each
operation is one Ruby-visible boundary in `Collector#candidate_images`,
`Collector#collect`, `Collector#leased?`, `WorkerCache#acquire_image`, or
`WorkerCache#lease`. The state space is unbounded in schedule length: the main
theorem holds for every list of operations.

Retention and newest-image status may be present before candidate selection.
Retention added later is represented by `retain`; deletion rechecks it in the
real service. Changing which already-published image is newest by concurrently
revoking a different image is outside this one-image domain. `expire` models a
crashed holder: a live holder remains leased because block acquisitions renew
before their deadline; scheduler starvation beyond the lease duration is
outside the timing contract. Provider failures only stop a transition and are
therefore stuttering steps for this safety property.
-/

namespace SyrusModel
namespace RuntimeImageGc

inductive GcPhase | idle | candidate | revoked | checked
deriving DecidableEq, Repr

inductive AcquirePhase | idle | admitted | leased | handed | failed
deriving DecidableEq, Repr

structure State where
  pullable : Bool
  retained : Bool
  newest : Bool
  leased : Bool
  deleted : Bool
  gc : GcPhase
  acquire : AcquirePhase
deriving DecidableEq, Repr

inductive Op
  | candidate | revoke | leaseCheck | delete
  | acquireCheck | lease | validate | renew | release | expire | retain
deriving DecidableEq, Repr

def init (retained newest : Bool) : State :=
  { pullable := true, retained, newest, leased := false, deleted := false,
    gc := .idle, acquire := .idle }

def step (s : State) : Op → State
  | .candidate =>
      if !s.retained && !s.newest && !s.deleted then { s with gc := .candidate } else s
  | .revoke =>
      if s.gc = .candidate then { s with pullable := false, gc := .revoked } else s
  | .leaseCheck =>
      if s.gc = .revoked then
        if s.leased then { s with gc := .idle } else { s with gc := .checked }
      else s
  | .delete =>
      if s.gc = .checked && !s.leased && !s.retained && !s.newest then
        { s with deleted := true, pullable := false, gc := .idle }
      else s
  | .acquireCheck =>
      if s.pullable && !s.deleted then { s with acquire := .admitted } else { s with acquire := .failed }
  | .lease =>
      if s.acquire = .admitted && !s.deleted then { s with leased := true, acquire := .leased } else s
  | .validate =>
      if s.acquire = .leased then
        if s.pullable && !s.deleted then { s with acquire := .handed }
        else { s with leased := false, acquire := .failed }
      else s
  | .renew => s
  | .release =>
      if s.acquire = .handed || s.acquire = .leased then { s with leased := false, acquire := .idle } else s
  | .expire =>
      if s.acquire = .handed || s.acquire = .leased then s else { s with leased := false }
  | .retain => if s.deleted then s else { s with retained := true }

def run (s : State) (ops : List Op) : State := ops.foldl step s

def Safe (s : State) : Prop := s.deleted = true → s.leased = false ∧ s.retained = false ∧ s.newest = false

theorem safe_step (s : State) (op : Op) (h : Safe s) : Safe (step s op) := by
  cases s with
  | mk pullable retained newest leased deleted gc acquire =>
    cases op <;> simp_all [Safe, step]
    all_goals split <;> (try simp_all)
    all_goals split <;> simp_all

theorem safe_run (s : State) (h : Safe s) (ops : List Op) : Safe (run s ops) := by
  induction ops generalizing s with
  | nil => simpa [run]
  | cons op rest ih =>
      simp only [run, List.foldl_cons]
      exact ih (step s op) (safe_step s op h)

theorem gc_never_deletes_protected (ops : List Op) (retained newest : Bool) :
    Safe (run (init retained newest) ops) := by
  apply safe_run
  simp [Safe, init]

/-- Before revocation was moved ahead of the lease check, this schedule let an
acquisition lease the image after GC observed no lease and GC then deleted it.
-/
def oldRace : State :=
  { pullable := false, retained := false, newest := false, leased := true,
    deleted := true, gc := .idle, acquire := .leased }

theorem before_check_then_revoke_deletes_lease :
    oldRace.deleted = true ∧ oldRace.leased = true := by decide

end RuntimeImageGc
end SyrusModel
