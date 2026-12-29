/-!
# Work definition isolation for automatic relaunches

A single Job's terminal Workflows are ordered by increasing id. Each row
carries the resolved WorkUnit kind (falling back to the trigger for old
Workflows). The caller supplies the definition chosen by the launcher.
We project before finding the latest failure or success. Job filtering,
registry resolution, stack topology and snapshot consistency are inputs,
since they are independent of projection. The listing groups jobs needing
rebase by the same selector as dispatch. A reachable descendant exists
exactly when a direct child passes the traversal predicate. The listing
preloads those children, parents and Epic edges. Dispatch reads them anew.
The model assumes equivalent evidence at a fixed snapshot and makes no
claim across snapshots or about independent cooldown and provider guards.
The example decision counts
ordinary queue failures for one Problem with no recorded repair attempts.
RepairSelection handles the general position fold after scope selection.
-/
namespace SyrusModel.RepairScope

structure Terminal where
  definition : Nat
  succeeded : Bool

def project (target : Nat) (rows : List Terminal) : List Terminal :=
  rows.filter fun row => row.definition == target

/-- Inserting another definition anywhere cannot change the selected
history, including its latest terminal Workflow and last success. -/
theorem unrelated_invisible (target : Nat) (before after : List Terminal)
    (row : Terminal) (h : row.definition ≠ target) :
    project target (before ++ row :: after) = project target (before ++ after) := by
  simp [project, List.filter_append, h]

/-- The newest failure is the input. Prior failures since success count
as ordinary replacements, so exceeding the limit opens the circuit. -/
def exhausted (target limit : Nat) (rows : List Terminal) : Bool :=
  let failures := (project target rows).foldl (fun n row => if row.succeeded then 0 else n + 1) 0
  decide (failures > limit)

theorem unrelated_preserves_exhaustion (target limit : Nat) (before after : List Terminal)
    (row : Terminal) (h : row.definition ≠ target) :
    exhausted target limit (before ++ row :: after) = exhausted target limit (before ++ after) := by
  unfold exhausted
  rw [unrelated_invisible target before after row h]

end SyrusModel.RepairScope
