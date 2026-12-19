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
  row : Option Record := none
  lock : Option Writer := none
  ciPhase : Phase := .acquire
  graderPhase : Phase := .acquire
  deriving DecidableEq, Repr

def phase (w : Writer) (s : State) : Phase :=
  match w with | .ci => s.ciPhase | .grader => s.graderPhase

def setPhase (w : Writer) (p : Phase) (s : State) : State :=
  match w with
  | .ci => { s with ciPhase := p }
  | .grader => { s with graderPhase := p }

/-- One scheduler step. Phases are acquire, lookup, write, release, finished.
    A writer that does not own the lock cannot advance. -/
def step (w : Writer) (s : State) : State :=
  match phase w s with
  | .acquire => if s.lock.isNone then setPhase w .lookup { s with lock := some w } else s
  | .lookup => if s.lock == some w then setPhase w .write s else s
  | .write =>
      if s.lock == some w then
        let row := some (setSignal w (s.row.getD ⟨false, false⟩))
        setPhase w .release { s with row := row }
      else s
  | .release => if s.lock == some w then setPhase w .finished { s with lock := none } else s
  | .finished => s

def run (schedule : List Writer) : State := schedule.foldl (fun s w => step w s) {}

def hasWritten (p : Phase) : Bool := p == .release || p == .finished

def carriesSignal (w : Writer) (row : Option Record) : Bool :=
  match w, row with
  | .ci, some r => r.ci
  | .grader, some r => r.grader
  | _, none => false

def invariant (s : State) : Bool :=
  (!hasWritten s.ciPhase || carriesSignal .ci s.row) &&
    (!hasWritten s.graderPhase || carriesSignal .grader s.row)

theorem invariant_step (w : Writer) (s : State) (h : invariant s = true) :
    invariant (step w s) = true := by
  cases w <;> cases s with
  | mk row lock ciPhase graderPhase =>
    cases row <;> cases ciPhase <;> cases graderPhase <;>
      simp_all [invariant, hasWritten, carriesSignal, step, phase, setPhase, setSignal] <;>
      split <;> simp_all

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
    (run schedule).row.toList.length ≤ 1 := by
  cases (run schedule).row <;> simp

def finished (s : State) : Bool :=
  s.ciPhase == .finished && s.graderPhase == .finished

def oneRecordWithBothSignals (s : State) : Bool :=
  match s.row with
  | some r => r.ci && r.grader
  | none => false

theorem after_every_interleaving (schedule : List Writer)
    (h : finished (run schedule) = true) :
    oneRecordWithBothSignals (run schedule) = true := by
  have hi := invariant_run schedule
  cases hr : (run schedule).row <;>
    simp_all [finished, invariant, hasWritten, oneRecordWithBothSignals, carriesSignal]

end OneRecord
end MainBranchHealthModel
