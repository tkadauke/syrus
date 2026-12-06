import SyrusModel.MergeExclusion
import SyrusModel.Oracle.Protocol

/-!
# Merge exclusion as an oracle model (formal/ORACLE.md)

`MergeExclusion` is a property of interleavings: no writer's write falls
between a landing lane's base check and its merge. The oracle makes that
comparable by fixing the interleaving. An input names three writers in
landing-start order (two landing lanes and one publish or emergency land)
and a schedule: which writer runs its next event. The answer is what each
scheduled turn does under `MergeLock`: take the lock (`acquire`), be refused
(`blocked`), or run the writer's next event once it holds it (`check`,
`write`, `release`), with the lock holder after the turn.

A turn's acquire is admitted when the lock is free and, for a writer that
waits in the landing queue (lanes and publish steps), no writer that started
landing earlier is also waiting for it (`MergeLock.try_acquire`'s FIFO). An
emergency land neither queues nor is queued behind.

The events taken form a `MergeExclusion.Event` trace. `fixture_traces_safe`
checks every fixture trace is `valid` with every writer locked and has no
intrusion, so a Ruby run that takes the same turns is in the model's safe set.
-/

namespace SyrusModel
namespace Oracle
namespace MergeExclusionOracle

open Lean
open MergeExclusion

/-- What a writer is, which decides its events and whether it queues. -/
inductive Writer
  | lane | hotfixSync | promotion | emergencyLand
  deriving DecidableEq, Repr

def writerTable : List (Writer × String) :=
  [(.lane, "lane"), (.hotfixSync, "hotfix_sync_publish"), (.promotion, "promotion_publish"),
   (.emergencyLand, "emergency_land")]
instance : BEq Writer := ⟨fun a b => decide (a = b)⟩
instance : ToJson Writer := ⟨enumToJson writerTable⟩
instance : FromJson Writer := ⟨enumFromJson "writer" writerTable⟩

/-- Waits in the landing queue (registers on its merge step and defers to
earlier-started waiters). -/
def Writer.queued : Writer → Bool
  | .emergencyLand => false
  | _ => true

/-- Writer `i`'s events while it holds the lock: a lane checks the base, then
merges; a publish and an emergency land only write. -/
def program (w : Writer) (i : Nat) : List Event :=
  match w with
  | .lane => [.check i, .write i, .release i]
  | _ => [.write i, .release i]

structure State where
  holder : Option Nat
  /-- Per writer: 0 before its acquire, `k + 1` after its acquire and `k`
  held events. -/
  phase : List Nat
  /-- Per writer: has asked for the lock and is still waiting for it. -/
  waiting : List Bool
  deriving Repr

def State.init (n : Nat) : State := ⟨none, List.replicate n 0, List.replicate n false⟩

/-- One turn's outcome: an event taken, or a refused acquire. -/
inductive Outcome
  | took (e : Event)
  | blocked
  deriving DecidableEq, Repr

def done (ws : List Writer) (s : State) (i : Nat) : Bool :=
  match ws[i]? with
  | some w => s.phase.getD i 0 > (program w i).length
  | none => true

/-- Writer `i` takes its turn. -/
def turn (ws : List Writer) (s : State) (i : Nat) : State × Outcome :=
  let w := ws.getD i .lane
  let phase := s.phase.getD i 0
  if phase == 0 then
    let earlier := (List.range i).any fun b => (ws.getD b .lane).queued && s.waiting.getD b false
    if s.holder.isNone && !(w.queued && earlier) then
      ({ holder := some i, phase := s.phase.set i 1, waiting := s.waiting.set i false }, .took (.acquire i))
    else
      ({ s with waiting := s.waiting.set i w.queued }, .blocked)
  else
    let e := (program w i).getD (phase - 1) (.release i)
    let holder := match e with
      | .release _ => none
      | _ => s.holder
    ({ s with holder := holder, phase := s.phase.set i (phase + 1) }, .took e)

def Outcome.name : Outcome → String
  | .took (.acquire _) => "acquire"
  | .took (.release _) => "release"
  | .took (.check _) => "check"
  | .took (.write _) => "write"
  | .blocked => "blocked"

/-- Run a schedule; turns of a finished writer are skipped. -/
def runSchedule (ws : List Writer) : State → List Nat → List (Nat × Outcome × Option Nat)
  | _, [] => []
  | s, i :: rest =>
    if done ws s i then runSchedule ws s rest
    else
      let (s', o) := turn ws s i
      (i, o, s'.holder) :: runSchedule ws s' rest

def trace (turns : List (Nat × Outcome × Option Nat)) : List Event :=
  turns.filterMap fun (_, o, _) => match o with
    | .took e => some e
    | .blocked => none

structure Input where
  /-- The writers, in the order they started landing. -/
  writers : List Writer
  /-- The writer that takes each turn. -/
  schedule : List Nat
  deriving ToJson, FromJson

structure Output where
  /-- What each scheduled turn did: `acquire`, `blocked`, `check`, `write`
  or `release`. -/
  events : List String
  /-- The lock holder after each turn. -/
  holders : List (Option Nat)
  /-- The trace is `MergeExclusion.valid` with every writer locked. -/
  valid : Bool
  /-- Some writer's write falls inside another's check-to-merge window. -/
  intruded : Bool
  deriving ToJson, FromJson

def answer (i : Input) : Output :=
  let turns := runSchedule i.writers (State.init i.writers.length) i.schedule
  let t := trace turns
  { events := turns.map fun (_, o, _) => o.name
    holders := turns.map fun (_, _, h) => h
    valid := valid (fun _ => true) none t
    intruded := (List.range i.writers.length).any fun w => intruded w t }

/-- Every schedule of `n` turns in which no finished writer is scheduled. -/
def schedules (ws : List Writer) : State → Nat → List (List Nat)
  | _, 0 => [[]]
  | s, n + 1 =>
    (List.range ws.length).flatMap fun i =>
      if done ws s i then [] else (schedules ws (turn ws s i).1 n).map (i :: ·)

/-- Two landing lanes and a publish at each landing-start position. An
emergency land does not queue, so its position changes nothing and it is
listed once. -/
def writerSets : List (List Writer) :=
  ([Writer.hotfixSync, .promotion].flatMap fun x =>
    [[x, .lane, .lane], [.lane, x, .lane], [.lane, .lane, x]]) ++ [[.lane, .lane, .emergencyLand]]

/-- Schedule length: long enough for a writer to finish while two others
queue, so the FIFO hand-over is reached. -/
def turns : Nat := 6

def cases : List Input :=
  writerSets.flatMap fun ws => (schedules ws (State.init ws.length) turns).map fun s => ⟨ws, s⟩

theorem fixture_traces_safe :
    cases.all (fun i => let o := answer i; o.valid && !o.intruded) = true := by
  native_decide

-- The FIFO hand-over: a publish holds the lock, lane 0 queues behind it, and
-- when it is released lane 1 (later) is refused while lane 0 takes it.
#guard (answer ⟨[.lane, .lane, .hotfixSync], [2, 0, 2, 2, 1, 0]⟩).events ==
  ["acquire", "blocked", "write", "release", "blocked", "acquire"]
-- An emergency land does not queue: it takes a free lock past a waiting lane.
#guard (answer ⟨[.lane, .lane, .emergencyLand], [1, 0, 1, 1, 1, 2]⟩).events ==
  ["acquire", "blocked", "check", "write", "release", "acquire"]

#guard cases.length == 4592

def model : Model := Model.ofFn "merge_exclusion" .fixture answer cases

end MergeExclusionOracle

/-- The models of this module. -/
def backfillHModels : List Model := [MergeExclusionOracle.model]

#guard backfillHModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
