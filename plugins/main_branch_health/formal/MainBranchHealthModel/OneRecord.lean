/-!
# Serialized health writers leave one record carrying both signals

`HealthCheck.record_ci_poll` and `record_grader_workflow` each look up a
commit's non-quorum record, then create it or update its own signal. The model
exposes those operations as separately interleavable lookup and write steps.

Before serialization, both writers can observe no row and then each create
one (`before_two_records`). After serialization on the repository-state row,
the writers acquire, look up, write, and release under one lock. Exhausting
every eight-choice schedule proves that every schedule in which both writers
finish leaves at most one row, and that row contains both signals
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

structure State where
  rows : List Record := []
  lock : Option Writer := none
  ciPc : Nat := 0
  graderPc : Nat := 0
  deriving DecidableEq, Repr

def pc (w : Writer) (s : State) : Nat :=
  match w with | .ci => s.ciPc | .grader => s.graderPc

def setPc (w : Writer) (n : Nat) (s : State) : State :=
  match w with
  | .ci => { s with ciPc := n }
  | .grader => { s with graderPc := n }

/-- One scheduler step. PCs are acquire, lookup, write, release, finished.
    A writer that does not own the lock cannot advance. -/
def step (w : Writer) (s : State) : State :=
  match pc w s with
  | 0 => if s.lock.isNone then setPc w 1 { s with lock := some w } else s
  | 1 => if s.lock == some w then setPc w 2 s else s
  | 2 =>
      if s.lock == some w then
        let rows := if s.rows.isEmpty
          then [setSignal w ⟨false, false⟩]
          else s.rows.map (setSignal w)
        setPc w 3 { s with rows := rows }
      else s
  | 3 => if s.lock == some w then setPc w 4 { s with lock := none } else s
  | _ => s

def run (schedule : List Writer) : State := schedule.foldl (fun s w => step w s) {}

def schedules : Nat → List (List Writer)
  | 0 => [[]]
  | n + 1 => (schedules n).flatMap fun tail => [.ci :: tail, .grader :: tail]

def finished (s : State) : Bool := s.ciPc == 4 && s.graderPc == 4

def invariant (s : State) : Bool :=
  s.rows.length ≤ 1 && s.rows.all fun r => r.ci && r.grader

theorem after_every_interleaving :
    (schedules 8).all (fun schedule =>
      let s := run schedule
      !finished s || invariant s) = true := by native_decide

end OneRecord
end MainBranchHealthModel
