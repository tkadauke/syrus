/-!
# Source sweeps preserve active and starting sessions

The server-driven sweep is a two-boundary protocol. The worker first advances a
process-local monotonic generation, a random process incarnation, and an
independent wall-clock age cutoff. The server then reads its authoritative
live-session list, and deletion finally rechecks each source under its
per-session mutex. A session already
active or starting at the live read is listed. A session that starts after the
read creates or touches its source in the marker's generation or a later one,
so it is not eligible for that sweep even if the wall clock moves backwards.
`touchedAfterMarker` abstracts the Ruby comparison between the session's saved
touch generation and the sweep generation; wall-clock age affects only
`oldAtMarker`. `sameIncarnation` is the Ruby equality check that makes a marker
from a previous worker process stutter. `SourceStore#status` no longer invokes
expiry for unrelated sessions; the age-based sweep requires the same live list
and marker.

`expireBefore` retains the former mtime-only expiry behavior. Its named
counterexample shows an old active session losing its source.
-/
namespace SyrusModel.SourceSweep

inductive SessionState | inactive | starting | active
deriving DecidableEq, Repr

inductive SweepPhase | idle | marked | listed
deriving DecidableEq, Repr

structure State where
  session : SessionState
  phase : SweepPhase
  source : Bool
  oldAtMarker : Bool
  liveListed : Bool := false
  touchedAfterMarker : Bool := false
  sameIncarnation : Bool := true
  deleted : Bool := false
deriving DecidableEq, Repr

inductive Op | mark | readLive | start | activate | touch | restart | delete
deriving DecidableEq, Repr

def isProtected (s : State) : Bool := s.session != .inactive

def step (s : State) : Op → State
  | .mark => { s with phase := .marked, liveListed := false, touchedAfterMarker := false, sameIncarnation := true }
  | .readLive =>
      if s.phase = .marked then
        { s with phase := .listed, liveListed := isProtected s }
      else s
  | .start =>
      let started := { s with session := .starting }
      let sourced := { started with source := true }
      let restored := { sourced with deleted := false }
      { restored with touchedAfterMarker := decide (s.phase != .idle && s.sameIncarnation) }
  | .activate =>
      if s.session = .starting then { s with session := .active } else s
  | .touch =>
      if isProtected s && s.source then
        { s with touchedAfterMarker := decide (s.phase != .idle && s.sameIncarnation) }
      else s
  | .restart => { s with touchedAfterMarker := false, sameIncarnation := false }
  | .delete =>
      if s.phase = .listed && s.source && s.oldAtMarker &&
          s.sameIncarnation && !s.liveListed && !s.touchedAfterMarker then
        { s with source := false, deleted := true, phase := .idle }
      else s

def run (s : State) (ops : List Op) : State := ops.foldl step s

def Safe (s : State) : Prop := isProtected s = true → s.deleted = false

def Valid (s : State) : Prop :=
  Safe s ∧ (isProtected s = true → s.phase = .listed →
    s.liveListed = true ∨ s.touchedAfterMarker = true ∨ s.sameIncarnation = false)

theorem step_valid (s : State) (op : Op) (valid : Valid s) : Valid (step s op) := by
  cases s with
  | mk session phase source oldAtMarker liveListed touchedAfterMarker sameIncarnation deleted =>
    cases session <;> cases phase <;> cases op <;>
      simp_all [Valid, Safe, isProtected, step] <;>
      split <;> simp_all

theorem every_schedule_valid (s : State) (valid : Valid s) (ops : List Op) :
    Valid (run s ops) := by
  induction ops generalizing s with
  | nil => simpa [run]
  | cons op rest ih =>
      simp only [run, List.foldl_cons]
      exact ih (step s op) (step_valid s op valid)

theorem every_schedule_safe (s : State) (valid : Valid s) (ops : List Op) :
    Safe (run s ops) := by
  exact (every_schedule_valid s valid ops).1

def expireBefore (s : State) : State :=
  if s.source && s.oldAtMarker then { s with source := false, deleted := true } else s

/-- The former expiry sweep ignored liveness and deleted an old active source. -/
example :
    let activeOld : State := {
      session := .active, phase := .idle, source := true, oldAtMarker := true
    }
    (expireBefore activeOld).deleted = true ∧ isProtected (expireBefore activeOld) = true := by
  decide

end SyrusModel.SourceSweep
