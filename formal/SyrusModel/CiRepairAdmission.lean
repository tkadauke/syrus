/-!
# CI repair admission: one repair per repository base

CI repair admission has two guards. `PollPullRequestJob#react_to_ci_failures`
first asks `active_ci_repair_for_same_base?`; concurrent polls can both observe
an empty set and each materialize a queued, Job-scoped WorkUnit. Before either
unit starts, `WorkUnits::Gates::CiRepairSafety#call` asks
`active_duplicate_for_base`. A queued unit yields to an older queued unit, and
every queued unit yields to a running unit. Thus materialization may race, but
admission does not.

The model enumerates all 20 order-preserving interleavings of two polls. Each
poll performs lookup, materialization, and gate evaluation. `at_most_one_repair`
checks every schedule, both possible materialization/ID orders, and every guard
result reachable from the model. The finite domain is exactly two autonomous
polls for distinct Job heads in one repository with one shared nonblank base,
starting with no reserving repair. This is the concurrent-trigger case; more
than two polls, an initially active repair, manual or main-branch repair,
blank/different bases, and a changing head/base are outside the model.

Queued and running units reserve the base; blocked units do not. Database row
visibility after WorkUnit materialization is assumed: the launch transaction
commits before the gate runs. No row-lock assumption is needed.
-/

namespace SyrusModel
namespace CiRepairAdmission

inductive UnitState where
  | queued | running | blocked
  deriving DecidableEq, Repr

structure Unit where
  poll : Nat
  id : Nat
  state : UnitState
  deriving DecidableEq, Repr

structure State where
  pc : List Nat
  sawClear : List Bool
  units : List Unit
  nextId : Nat
  deriving DecidableEq, Repr

def setAt {α} : List α → Nat → α → List α
  | [], _, _ => []
  | _ :: tail, 0, value => value :: tail
  | head :: tail, n + 1, value => head :: setAt tail n value

def reserving (unit : Unit) : Bool := unit.state == .queued || unit.state == .running

def replaceUnit (units : List Unit) (poll : Nat) (state : UnitState) : List Unit :=
  units.map fun unit => if unit.poll == poll then { unit with state } else unit

def duplicateFor (units : List Unit) (candidate : Unit) : Bool :=
  units.any fun other =>
    other.poll != candidate.poll &&
      (other.state == .running || (other.state == .queued && other.id < candidate.id))

/-- One poll step, mirroring lookup, WorkUnit materialization, then the launch
gate. Picks after a poll finishes are no-ops. -/
def step (s : State) (poll : Nat) : State :=
  match s.pc.getD poll 3 with
  | 0 =>
      let clear := !s.units.any reserving
      { s with pc := setAt s.pc poll 1, sawClear := setAt s.sawClear poll clear }
  | 1 =>
      if s.sawClear.getD poll false then
        { s with
          pc := setAt s.pc poll 2
          units := s.units ++ [{ poll := poll, id := s.nextId, state := .queued }]
          nextId := s.nextId + 1 }
      else { s with pc := setAt s.pc poll 3 }
  | 2 =>
      match s.units.find? (·.poll == poll) with
      | none => { s with pc := setAt s.pc poll 3 }
      | some candidate =>
          let state := if duplicateFor s.units candidate then .blocked else .running
          { s with pc := setAt s.pc poll 3, units := replaceUnit s.units poll state }
  | _ => s

def initial : State := { pc := [0, 0], sawClear := [false, false], units := [], nextId := 0 }

def run (schedule : List Nat) : State := schedule.foldl step initial

/-- Every order-preserving interleaving of three steps from each poll. -/
def schedules : Nat → Nat → List (List Nat)
  | 0, 0 => [[]]
  | a + 1, 0 => (schedules a 0).map (0 :: ·)
  | 0, b + 1 => (schedules 0 b).map (1 :: ·)
  | a + 1, b + 1 =>
      (schedules a (b + 1)).map (0 :: ·) ++ (schedules (a + 1) b).map (1 :: ·)

def admittedCount (s : State) : Nat := s.units.countP (·.state == .running)

theorem twenty_schedules : (schedules 3 3).length = 20 := by native_decide

/-- Across every schedule in the stated finite domain, at most one repair is
admitted (running). -/
theorem at_most_one_repair :
    (schedules 3 3).all (fun schedule => admittedCount (run schedule) ≤ 1) = true := by
  native_decide

/-- The cross-Job poll check really can race: both polls can materialize a
queued repair before either gate evaluates. The launch gate, not the poll
check, closes this interleaving. -/
theorem both_materialize_before_gate :
    (run [0, 1, 0, 1]).units.length = 2 := by decide

end CiRepairAdmission
end SyrusModel
