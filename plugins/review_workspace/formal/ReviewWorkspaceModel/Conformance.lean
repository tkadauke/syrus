import ReviewWorkspaceModel.CurrentHead
import SyrusModel.Oracle.Protocol

/-!
# The review workspace's current head as an oracle model (formal/ORACLE.md)

Served by `review_workspace_oracle` (`ReviewWorkspaceModel.Oracle`). The
answer is `CurrentHead.currentHead` for the Job and `CurrentHead.barrierHead`
for each of its workflows; `formal/regenerate-fixtures` writes
`plugins/review_workspace/formal/fixtures/review_workspace_current_head.json`,
which `plugins/review_workspace/spec/formal/current_head_conformance_spec.rb`
compares with `ReviewWorkspacePlugin::CurrentHead.call` and
`Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha`.
-/

namespace ReviewWorkspaceModel
namespace Conformance

open Lean SyrusModel.Oracle CurrentHead

structure CurrentHeadInput where
  /-- The Job's workflows, newest first; each its succeeded implement or
  respond steps, latest first; each step the head its newest run recorded
  (`null` for none). Heads are small numbers the spec turns into SHAs. -/
  workflows : List (List (Option Nat))
  deriving ToJson, FromJson

structure CurrentHeadOutput where
  /-- `CurrentHead.call`. -/
  current_head : Option Nat
  /-- `reviewed_head_sha` of each workflow, in input order. -/
  barrier_heads : List (Option Nat)
  deriving ToJson, FromJson

def currentHeadAnswer (i : CurrentHeadInput) : CurrentHeadOutput :=
  { current_head := currentHead i.workflows, barrier_heads := i.workflows.map barrierHead }

/-- Every Job of `CurrentHead.jobs`: up to two workflows of up to two steps. -/
def currentHeadModel : Model :=
  Model.ofFn "review_workspace_current_head" .fixture currentHeadAnswer (jobs.map fun j => ⟨j⟩)

/-- The review_workspace models, in fixture order. -/
def models : List Model := [currentHeadModel]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [183]
-- The newest workflow with a head wins over an older one's later head.
#guard (currentHeadAnswer ⟨[[none], [some 2, some 1]]⟩).current_head == some 2
#guard (currentHeadAnswer ⟨[[none], [some 2, some 1]]⟩).barrier_heads == [none, some 2]

end Conformance
end ReviewWorkspaceModel
