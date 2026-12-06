/-!
# The review workspace shows the commit the review gates judge

The review workspace's decision brief shows `current_head_sha`
(`ReviewWorkspacePlugin::CurrentHead`): across the Job's workflows, newest
workflow first and latest step first, the head of the newest run of the
first succeeded `implement`/`respond` step that recorded one. The required
review gates stamp and compare `Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha`
for one workflow: the same walk inside that workflow.

Proved for every Job of up to two workflows, each with up to two succeeded
mutation steps that recorded a head or not: `CurrentHead` is the barrier's
head of the newest workflow that has one (`matches_barrier`), and it is
absent only when no workflow has one (`absent_only_when_unknown`). So the
workspace never presents an older commit as the one a newer workflow's gates
judged.
-/

namespace ReviewWorkspaceModel
namespace CurrentHead

/-- A succeeded mutation step: the head its newest run recorded, if any.
Steps are listed latest first. -/
abbrev Step := Option Nat
/-- A workflow's succeeded mutation steps, latest first. -/
abbrev Workflow := List Step

/-- `ImmutableReviewHeadBarrier.reviewed_head_sha`. -/
def barrierHead (w : Workflow) : Option Nat := (w.find? Option.isSome).bind id

/-- `CurrentHead.call`: workflows newest first, steps latest first,
`filter_map(head).first`. -/
def currentHead (ws : List Workflow) : Option Nat := (ws.flatMap id |>.filterMap id).head?

/-- The barrier's head of the newest workflow that has one. -/
def newestBarrierHead : List Workflow → Option Nat
  | [] => none
  | w :: rest => match barrierHead w with
    | some h => some h
    | none => newestBarrierHead rest

def steps : List Step := [none, some 1, some 2]
def workflows : List Workflow := [[]] ++ steps.map ([·]) ++ steps.flatMap fun a => steps.map fun b => [a, b]
def jobs : List (List Workflow) :=
  [[]] ++ workflows.map ([·]) ++ workflows.flatMap fun a => workflows.map fun b => [a, b]

theorem matches_barrier : jobs.all (fun j => currentHead j == newestBarrierHead j) = true := by decide

theorem absent_only_when_unknown :
    jobs.all (fun j => currentHead j != none || j.all (fun w => barrierHead w == none)) = true := by decide

end CurrentHead
end ReviewWorkspaceModel
