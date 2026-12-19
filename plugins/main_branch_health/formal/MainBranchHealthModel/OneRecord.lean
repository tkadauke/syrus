/-!
# Serialized health writers leave one record carrying both signals

`HealthCheck.record_ci_poll` and `record_grader_workflow` each look up a
commit's non-quorum record, then create it or update its own signal. The model
exposes those operations as separately interleavable lookup and write steps.

Before serialization, both writers can observe no row and then each create
one (`before_two_records`). After serialization on the repository-state row,
the writers acquire, look up, write, and release under one lock. An invariant
preserved by every scheduler step proves that every schedule in which both
writers finish leaves one row containing both signals
(`after_every_interleaving`). Quorum records are not part of this protocol.
-/

namespace MainBranchHealthModel
namespace OneRecord

inductive Writer where | ci | grader
  deriving DecidableEq, Repr

structure Record where
  ci : Bool
  grader : Bool
  deriving DecidableEq, Repr

structure BeforeState where
  rows : List Record := []
  ciFound : Bool := false
  graderFound : Bool := false
  deriving DecidableEq, Repr

def beforeLookup (w : Writer) (s : BeforeState) : BeforeState :=
  match w with
  | .ci => { s with ciFound := !s.rows.isEmpty }
  | .grader => { s with graderFound := !s.rows.isEmpty }

def setSignal (w : Writer) (r : Record) : Record :=
  match w with
  | .ci => { r with ci := true }
  | .grader => { r with grader := true }

def beforeWrite (w : Writer) (s : BeforeState) : BeforeState :=
  let found := match w with | .ci => s.ciFound | .grader => s.graderFound
  if found then
    { s with rows := s.rows.map (setSignal w) }
  else
    { s with rows := setSignal w ⟨false, false⟩ :: s.rows }

theorem before_two_records :
    let s0 : BeforeState := {}
    let s1 := beforeLookup .ci s0
    let s2 := beforeLookup .grader s1
    let s3 := beforeWrite .ci s2
    let s4 := beforeWrite .grader s3
    s4.rows.length = 2 := by decide

inductive Phase where | acquire | lookup | write | release | finished
  deriving DecidableEq, Repr

structure State where
  rows : List Record := []
  lock : Option Writer := none
  ciFound : Bool := false
  graderFound : Bool := false
  ciPhase : Phase := .acquire
  graderPhase : Phase := .acquire
  deriving DecidableEq, Repr

def phase (w : Writer) (s : State) : Phase :=
  match w with | .ci => s.ciPhase | .grader => s.graderPhase

def setPhase (w : Writer) (p : Phase) (s : State) : State :=
  match w with
  | .ci => { s with ciPhase := p }
  | .grader => { s with graderPhase := p }

def setFound (w : Writer) (found : Bool) (s : State) : State :=
  match w with
  | .ci => { s with ciFound := found }
  | .grader => { s with graderFound := found }

def found (w : Writer) (s : State) : Bool :=
  match w with | .ci => s.ciFound | .grader => s.graderFound

/-- One scheduler step. Phases are acquire, lookup, write, release, finished.
    A writer that does not own the lock cannot advance. -/
def step (w : Writer) (s : State) : State :=
  match phase w s with
  | .acquire => if s.lock.isNone then setPhase w .lookup { s with lock := some w } else s
  | .lookup =>
      if s.lock == some w then
        setPhase w .write (setFound w (!s.rows.isEmpty) s)
      else s
  | .write =>
      if s.lock == some w then
        let rows := if found w s
          then s.rows.map (setSignal w)
          else setSignal w ⟨false, false⟩ :: s.rows
        setPhase w .release { s with rows := rows }
      else s
  | .release => if s.lock == some w then setPhase w .finished { s with lock := none } else s
  | .finished => s

def run (schedule : List Writer) : State := schedule.foldl (fun s w => step w s) {}

def hasWritten (p : Phase) : Bool := p == .release || p == .finished

def active (p : Phase) : Bool :=
  p == .lookup || p == .write || p == .release

def isWrite (p : Phase) : Bool := p == .write

def carriesSignal (w : Writer) (rows : List Record) : Bool :=
  rows.any fun row => match w with | .ci => row.ci | .grader => row.grader

def invariant (s : State) : Bool :=
  s.rows.length ≤ 1 &&
    (!active s.ciPhase || s.lock == some .ci) &&
    (!active s.graderPhase || s.lock == some .grader) &&
    (s.lock != some .ci || active s.ciPhase) &&
    (s.lock != some .grader || active s.graderPhase) &&
    (!isWrite s.ciPhase || s.ciFound == !s.rows.isEmpty) &&
    (!isWrite s.graderPhase || s.graderFound == !s.rows.isEmpty) &&
    (!hasWritten s.ciPhase || carriesSignal .ci s.rows) &&
    (!hasWritten s.graderPhase || carriesSignal .grader s.rows)

theorem invariant_step (w : Writer) (s : State) (h : invariant s = true) :
    invariant (step w s) = true := by
  cases w <;> cases s with
  | mk rows lock ciFound graderFound ciPhase graderPhase =>
    cases rows with
    | nil =>
      cases lock with
      | none =>
        cases ciPhase <;> cases graderPhase <;>
          simp_all [invariant, active, isWrite, hasWritten, carriesSignal, step,
            phase, setPhase]
      | some owner =>
        cases owner <;> cases ciPhase <;> cases graderPhase <;>
          simp_all [invariant, active, isWrite, hasWritten, carriesSignal, step,
            phase, setPhase, setFound, found, setSignal]
    | cons head tail =>
      cases tail with
      | nil =>
        cases lock with
        | none =>
          cases ciPhase <;> cases graderPhase <;>
            simp_all [invariant, active, isWrite, hasWritten, carriesSignal, step,
              phase, setPhase]
        | some owner =>
          cases owner <;> cases ciPhase <;> cases graderPhase <;>
            simp_all [invariant, active, isWrite, hasWritten, carriesSignal, step,
              phase, setPhase, setFound, found, setSignal]
      | cons second rest => simp_all [invariant]

theorem invariant_fold (schedule : List Writer) (s : State)
    (h : invariant s = true) :
    invariant (schedule.foldl (fun state writer => step writer state) s) = true := by
  induction schedule generalizing s with
  | nil => exact h
  | cons w rest ih =>
    simp only [List.foldl_cons]
    exact ih (step w s) (invariant_step w s h)

theorem invariant_run (schedule : List Writer) : invariant (run schedule) = true := by
  exact invariant_fold schedule {} (by decide)

theorem at_most_one_after_every_interleaving (schedule : List Writer) :
    (run schedule).rows.length ≤ 1 := by
  have hi := invariant_run schedule
  simp_all [invariant]

def finished (s : State) : Bool :=
  s.ciPhase == .finished && s.graderPhase == .finished

def oneRecordWithBothSignals (s : State) : Bool :=
  match s.rows with
  | [row] => row.ci && row.grader
  | _ => false

theorem after_every_interleaving (schedule : List Writer)
    (h : finished (run schedule) = true) :
    oneRecordWithBothSignals (run schedule) = true := by
  have hi := invariant_run schedule
  cases hr : (run schedule).rows with
  | nil => simp_all [finished, invariant, hasWritten, carriesSignal]
  | cons head tail =>
    cases tail <;>
      simp_all [finished, invariant, hasWritten, oneRecordWithBothSignals, carriesSignal]

end OneRecord
end MainBranchHealthModel
