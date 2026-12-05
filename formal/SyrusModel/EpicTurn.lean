/-!
# Linear Epics: one child implements at a time

`StepDispatcher.epic_sibling_blocking?` gives a linear Epic's implementation
turn to a running sibling, else to the oldest queued one. Two ways around it:

1. **Bypass.** The rule runs only in `start_workflow`. A step retry
   (`RetryFailedStepEnqueuer`) reopens a *failed* implementation Workflow and
   creates its Run directly. A failed sibling does not hold the turn, so the
   next sibling may already be running.
2. **Race.** The rule reads "is a sibling running?" and "who is the oldest
   queued?" in two queries. A sibling whose RunJob flips it from queued to
   running between them is in neither answer.

Workflows (one per child, ordered by creation) are `queued`, `running`,
`failed` or `done`.
-/

namespace SyrusModel
namespace EpicTurn

inductive W where | queued | running | failed | done deriving DecidableEq, Repr

variable {n : Nat}

def upd (f : Fin n → W) (i : Fin n) (v : W) : Fin n → W := fun j => if j = i then v else f j

def running (s : Fin n → W) : Nat := ((List.finRange n).filter fun i => s i = .running).length

/-- The oldest queued Workflow (lowest index), from one snapshot. -/
def oldestQueued (s : Fin n → W) : Option (Fin n) := (List.finRange n).find? fun i => s i = .queued

/-- The rule evaluated on a single snapshot. -/
def mayStart (s : Fin n → W) (i : Fin n) : Bool :=
  !((List.finRange n).any fun j => j != i && s j = .running) &&
    (match oldestQueued s with | some w => w == i | none => true)

/-- `start_workflow` with the rule evaluated atomically. -/
def start (s : Fin n → W) (i : Fin n) : Fin n → W :=
  if s i = .queued && mayStart s i then upd s i .running else s

/-- Old step retry: reopen a failed Workflow and run it, no rule. -/
def retryUnguarded (s : Fin n → W) (i : Fin n) : Fin n → W :=
  if s i = .failed then upd s i .running else s

/-- Fixed step retry: the rule is applied where every Run is created. -/
def retryGuarded (s : Fin n → W) (i : Fin n) : Fin n → W :=
  if s i = .failed && !((List.finRange n).any fun j => j != i && s j = .running) then upd s i .running else s

def fail (s : Fin n → W) (i : Fin n) : Fin n → W := if s i = .running then upd s i .failed else s
def finish (s : Fin n → W) (i : Fin n) : Fin n → W := if s i = .running then upd s i .done else s

def OneRunning (s : Fin n → W) : Bool := running s ≤ 1

/-! ## Counterexamples -/

/-- Bypass: A fails, B takes the turn, A's failed step is retried. -/
theorem retry_bypass :
    let s0 : Fin 2 → W := fun _ => .queued
    let s := retryUnguarded (start (fail (start s0 0) 0) 1) 0
    OneRunning s = false := by decide

/-- Race: B reads "nobody running" while A is still queued; A's RunJob then
    flips A to running; B reads the queued list, which no longer has A, and
    takes the turn. -/
theorem two_query_race :
    let s0 : Fin 2 → W := fun _ => .queued
    -- B's first query: is any sibling running?
    let noneRunning := !((List.finRange 2).any fun j => j != 1 && s0 j = .running)
    -- A was the winner and its RunJob starts now.
    let s1 := upd s0 0 .running
    -- B's second query sees the queued list without A.
    let bWins := (match oldestQueued s1 with | some w => w == 1 | none => true)
    noneRunning = true ∧ bWins = true ∧ OneRunning (upd s1 1 .running) = false := by decide

/-! ## With the fix, every reachable state has at most one running child -/

inductive Op (n : Nat) where
  | start (i : Fin n) | retry (i : Fin n) | fail (i : Fin n) | finish (i : Fin n)

def apply (s : Fin n → W) : Op n → (Fin n → W)
  | .start i => start s i
  | .retry i => retryGuarded s i
  | .fail i => fail s i
  | .finish i => finish s i

def allStates : (k : Nat) → List (Fin k → W)
  | 0 => [fun i => i.elim0]
  | k + 1 => (allStates k).flatMap fun f =>
      [W.queued, W.running, W.failed, W.done].map fun w =>
        fun i : Fin (k + 1) => if h : i.val = 0 then w else f ⟨i.val - 1, by omega⟩

def allOps (k : Nat) : List (Op k) :=
  (List.finRange k).flatMap fun i => [Op.start i, Op.retry i, Op.fail i, Op.finish i]

/-- Every operation preserves "at most one running child", for every Epic of
    up to 4 children and every state. -/
def preserved (k : Nat) : Bool :=
  (allStates k).all fun s => !(OneRunning s) || (allOps k).all fun o => OneRunning (apply s o)

theorem fixed_preserves_one_running : preserved 4 = true := by native_decide


/-! ## The turn skip for a child waiting on a queued sibling

`epic_sibling_turn_winner`: among the queued children (oldest first), the
first whose Job does not wait on another *queued* child takes the turn; if
every queued child waits on one, the oldest takes it. A linear Epic's
`JobDependency` rows form one chain (`linear_chain_within_epic`: no merge, no
fork) without cycles (`no_cycle`, LandingUnitCycle.lean). `w i = some j`:
child `i` waits on child `j` (the dependency is not yet satisfied).
-/

/-- The queued children, oldest first. -/
def queuedList (s : Fin n → W) : List (Fin n) := (List.finRange n).filter fun i => s i = .queued

/-- `epic_sibling_turn_winner`. -/
def turnWinner (s : Fin n → W) (w : Fin n → Option (Fin n)) : Option (Fin n) :=
  let q := queuedList s
  match q.find? (fun i => !(q.any fun j => w i == some j)) with
  | some i => some i
  | none => q.head?

/-- `!epic_sibling_blocking?` with dependencies. -/
def mayStartW (s : Fin n → W) (w : Fin n → Option (Fin n)) (i : Fin n) : Bool :=
  !((List.finRange n).any fun j => j != i && s j = .running) &&
    (match turnWinner s w with | some x => x == i | none => true)

def startW (s : Fin n → W) (w : Fin n → Option (Fin n)) (i : Fin n) : Fin n → W :=
  if s i = .queued && mayStartW s w i then upd s i .running else s

/-- Every `w : Fin k → Option (Fin k)`. -/
def allWaits : (k : Nat) → List (Fin k → Option (Fin k))
  | k => ((List.finRange k).foldr (fun _ acc =>
      acc.flatMap fun ws => (none :: (List.finRange k).map some).map fun v => ws ++ [v]) [[]]).filterMap
      fun ws => if h : ws.length = k then some (fun i => ws[i.val]'(by omega)) else none

/-- Follow `w` from `i` for `fuel` steps; true when it comes back to a node
already seen (a cycle). -/
def hasCycleFrom (w : Fin n → Option (Fin n)) : Nat → Fin n → List (Fin n) → Bool
  | 0, _, _ => false
  | fuel + 1, i, seen =>
    if seen.contains i then true
    else match w i with
      | none => false
      | some j => hasCycleFrom w fuel j (i :: seen)

/-- What `JobDependency` validation admits inside a linear Epic: no self
reference, no fork, no cycle (each child waits on at most one sibling by
construction). -/
def validChain (w : Fin n → Option (Fin n)) : Bool :=
  (List.finRange n).all (fun i => w i != some i) &&
  (List.finRange n).all (fun i => (List.finRange n).all fun j =>
    i == j || w i == none || w i != w j) &&
  (List.finRange n).all fun i => !hasCycleFrom w (n + 1) i []

def validWaits (k : Nat) : List (Fin k → Option (Fin k)) := (allWaits k).filter validChain

theorem three_children_have_thirteen_chains : (validWaits 3).length = 13 := by native_decide

/-- Without dependencies the skip changes nothing: it is the old rule. -/
theorem no_waits_is_old_rule :
    (allStates 3).all (fun s => (List.finRange 3).all fun i =>
      mayStartW s (fun _ => none) i == mayStart s i) = true := by native_decide

/-- Safety is untouched: starting under the skip keeps at most one running
child, for every state, every admitted chain and every child, up to 4. -/
theorem skip_preserves_one_running :
    ([1, 2, 3, 4].all fun k =>
      (allStates k).all fun s => !(OneRunning s) ||
        (validWaits k).all fun w => (List.finRange k).all fun i => OneRunning (startW s w i)) = true := by
  native_decide

/-- Liveness: with no child running, the turn goes to a queued child that does
not wait on another queued child, so its own dependency gate does not hold it
back on a sibling that cannot start. Every admitted chain, up to 4 children. -/
theorem winner_never_waits_on_queued :
    ([1, 2, 3, 4].all fun k =>
      (allStates k).all fun s => (running s != 0) ||
        (validWaits k).all fun w =>
          match turnWinner s w with
          | none => true
          | some x => match w x with
            | none => true
            | some j => s j != .queued) = true := by
  native_decide

/-- Why cycle validation matters: with two queued children waiting on each
other, the fallback hands the turn to a child that waits on a queued sibling,
and neither can start. -/
theorem cycle_deadlocks :
    let s : Fin 2 → W := fun _ => .queued
    let w : Fin 2 → Option (Fin 2) := fun i => if i = 0 then some 1 else some 0
    validChain w = false ∧ turnWinner s w = some 0 ∧ w 0 = some 1 ∧ s 1 = .queued := by
  decide

end EpicTurn
end SyrusModel
