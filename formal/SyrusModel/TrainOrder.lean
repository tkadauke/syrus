/-!
# DOC-44 Phase 3: a merge train integrates exactly its members, in dependency order

DOC-44: "Merge-train integration content is exactly the declared member set in
dependency order"; "Dependencies precede dependents".

`LandingBundleAssembler` (Epic trains and epicless job bundles) orders the
selected members with `LandingQueueProcessor#dependency_order`: Kahn's
algorithm over the members' prerequisites (stack parent and resolved job
dependencies, unless overridden), ties broken by the members' original order,
and any members left over (a dependency cycle) appended in original order.
`MergeTrainDispatcher` / `JobBundleDispatcher` store that order as member
positions, and `Steps::MergeTrainBuild` integrates each membership’s Job
(ordered by position). Recovery discovery also reads this association
in position order, with Jobs preloaded across a batch of failed trains.
Reservation uses a fresh locking read in the same order.

This file is that ordering, transcribed. Checked exhaustively over every
dependency graph on up to four members (`native_decide`):

* the result is a permutation of the members (`order_is_permutation`):
  nothing dropped, nothing duplicated, even with a cycle;
* for an acyclic graph every prerequisite precedes its dependent
  (`order_respects_dependencies`).

`spec/services/landing_queue_processor_dependency_order_spec.rb` checks the
Ruby method against the same two properties on random graphs. No bug found.
-/

namespace SyrusModel
namespace TrainOrder

/-- `deps j` are `j`'s prerequisites among the members (indices). -/
abbrev Graph := Nat → List Nat

/-- Kahn's algorithm as `dependency_order` runs it: always pick the
    lowest-index ready member. `fuel` bounds the loop (one pick per member). -/
def kahn (n : Nat) (deps : Graph) : Nat → List Nat → List Nat
  | 0, done => done
  | fuel + 1, done =>
    match (List.range n).find? (fun j => !done.contains j && (deps j).all (fun d => done.contains d || d ≥ n)) with
    | some j => kahn n deps fuel (done ++ [j])
    | none => done

/-- `ordered + jobs.reject { |job| ordered.include?(job) }` -/
def order (n : Nat) (deps : Graph) : List Nat :=
  let ordered := kahn n deps n []
  ordered ++ (List.range n).filter (fun j => !ordered.contains j)

def isPermutation (n : Nat) (xs : List Nat) : Bool :=
  xs.length == n && (List.range n).all (fun j => xs.count j == 1)

def respects (deps : Graph) (xs : List Nat) : Bool :=
  xs.zipIdx.all (fun (j, i) => (deps j).all (fun d => match xs.idxOf? d with
    | some k => k < i
    | none => true))

/-- No member reaches itself through prerequisites (depth `n` suffices). -/
def reach (deps : Graph) : Nat → Nat → List Nat
  | 0, _ => []
  | fuel + 1, j => (deps j) ++ (deps j).flatMap (reach deps fuel)

def acyclic (n : Nat) (deps : Graph) : Bool :=
  (List.range n).all (fun j => !(reach deps n j).contains j)

/-- Every graph on `n` members: each member's prerequisite set is a subset of
    the others, encoded as a bitmask. -/
def graphOf (n : Nat) (masks : List Nat) : Graph := fun j =>
  (List.range n).filter (fun d => d != j && (masks.getD j 0) / (2 ^ d) % 2 == 1)

def allMasks : Nat → Nat → List (List Nat)
  | 0, _ => [[]]
  | k + 1, n => (allMasks k n).flatMap (fun ms => (List.range (2 ^ n)).map (fun m => ms ++ [m]))

def checkAll (n : Nat) (p : Graph → Bool) : Bool := (allMasks n n).all (fun ms => p (graphOf n ms))

/-- The checks are not vacuous: a dependent placed before its prerequisite,
    or a dropped member, is caught. -/
example : respects (fun j => if j = 1 then [0] else []) [1, 0] = false := by decide
example : isPermutation 2 [0] = false := by decide

theorem order_is_permutation :
    (List.range 5).all (fun n => checkAll n (fun g => isPermutation n (order n g))) = true := by native_decide

theorem order_respects_dependencies :
    (List.range 5).all (fun n => checkAll n (fun g => !acyclic n g || respects g (order n g))) = true := by
  native_decide

/-- Removing the named conflict never re-sorts the retained Jobs. -/
def eject (xs : List Nat) (member : Nat) := xs.filter (· != member)

theorem eject_member_keeps_order (xs : List Nat) (member : Nat) :
    (eject xs member).Sublist xs ∧ member ∉ eject xs member := by
  exact ⟨List.filter_sublist, by simp [eject]⟩

/-- Check all graphs on zero through four members, refusing
    ejection whenever a retained Job still needs the excluded member. -/
theorem eject_member_respects_dependencies :
    (List.range 5).all (fun n => checkAll n (fun g =>
      !acyclic n g || (List.range n).all fun j =>
        let kept := eject (order n g) j
        !(kept.all fun k => !(g k).contains j) || respects g kept)) = true := by
  native_decide

/-- Positions come from the failed train, even when dependencies have
    changed since then. A missing Job target represents either an Epic
    (success supplied by its policy) or a pending edge. Parent closure
    and dependency success are external observations. Only explicit edges
    can be overridden. Exclusions include previous ejections. The source
    workflow and diagnostic supply those IDs and the named conflict.
    Authorization, scope, membership state, sibling, branch, ownership
    and capability checks can only reject more lists, so the theorem
    admits arbitrary lists. Positions are unique by the database index. -/
structure Edge where
  target : Option Nat
  pending : Bool
  succeeded : Bool

structure Requirements where
  parent : Option Nat
  merged : Bool
  overridden : Bool
  edges : List Edge

def readyAt (earlier kept excluded : List Nat) (r : Requirements) : Bool :=
  (r.parent.all earlier.contains || r.merged) &&
    (r.overridden || r.edges.all fun e =>
      e.target.any earlier.contains ||
        (!e.target.any kept.contains && !e.target.any excluded.contains && !e.pending && e.succeeded))

def recordedOrder (kept excluded : List Nat) (req : Nat → Requirements) : Bool :=
  !kept.isEmpty && kept.zipIdx.all fun (j, i) => readyAt (kept.take i) kept excluded (req j)

/-- For arbitrary recorded order, every retained explicit prerequisite
    without an override must already have appeared at this position. -/
theorem retained_precedes {xs excluded req j i e d}
    (ok : recordedOrder xs excluded req) (pos : (j, i) ∈ xs.zipIdx)
    (edge : e ∈ (req j).edges) (target : e.target = some d)
    (inside : d ∈ xs ∨ d ∈ excluded) (mandatory : (req j).overridden = false) :
    d ∈ xs.take i := by
  have ready := List.all_eq_true.mp (Bool.and_eq_true_iff.mp ok).2 _ pos
  have edges := (Bool.and_eq_true_iff.mp ready).2
  simp only [mandatory, Bool.false_or] at edges
  have he := List.all_eq_true.mp edges e edge
  rcases inside with h | h <;> simp [target, h] at he <;> exact he

/-- The graph contains all member prerequisites. JobDependency saves
    (including resolution and changing owners) and destroys take the affected
    owner locks. Creation also takes the prerequisite's restoration lock in
    ID order. Collapse acquisition to the last member lock: any conflicting
    edit committed before then is visible at the uncached READ COMMITTED
    load, and none can commit afterwards until release. Disjoint writes
    commute, so each edit may replace the entire graph. A preview can be
    arbitrarily old. Failed validation, lock failure, or rollback cannot
    add an accepted repair. External policy observations are fixed inputs. -/
abbrev Prerequisites := Nat → Requirements

inductive GraphPhase where
  | idle | editing | staged (next : Prerequisites)
  | locked | readGraph (seen : Prerequisites) | admitted

/-- The final parameter is the committed graph. Each transition represents
    a lock, write, commit, read, decision, or release. An abandoned repair
    may retry after any number of intervening edits. -/
inductive GraphRun (kept excluded : List Nat) :
    GraphPhase → Prerequisites → Prop where
  | preview (initial) : GraphRun kept excluded .idle initial
  | edit {g} : GraphRun kept excluded .idle g → GraphRun kept excluded .editing g
  | write {g} (next) : GraphRun kept excluded .editing g → GraphRun kept excluded (.staged next) g
  | commit {g next} : GraphRun kept excluded (.staged next) g → GraphRun kept excluded .idle next
  | acquire {g} : GraphRun kept excluded .idle g → GraphRun kept excluded .locked g
  | load {g} : GraphRun kept excluded .locked g → GraphRun kept excluded (.readGraph g) g
  | accept {g seen} : GraphRun kept excluded (.readGraph seen) g →
      recordedOrder kept excluded seen → GraphRun kept excluded .admitted g
  | release {phase g} : GraphRun kept excluded phase g → GraphRun kept excluded .idle g

/-- For every interleaving, the actual committed graph at admission
    satisfies the order check, including edits that won during preview. -/
theorem admission_checks_current_graph {kept excluded g}
    (run : GraphRun kept excluded .admitted g) :
    recordedOrder kept excluded g := by
  cases run with
  | accept read ok => cases read; exact ok

/-- No mandatory edge to a deferred or later position can slip through
    by changing the graph between preview and acquisition. -/
theorem admitted_prerequisite_precedes {xs excluded g j i e d}
    (run : GraphRun xs excluded .admitted g) (pos : (j, i) ∈ xs.zipIdx)
    (edge : e ∈ (g j).edges) (target : e.target = some d)
    (inside : d ∈ xs ∨ d ∈ excluded) (mandatory : (g j).overridden = false) :
    d ∈ xs.take i :=
  retained_precedes (admission_checks_current_graph run) pos edge target inside mandatory

end TrainOrder
end SyrusModel
