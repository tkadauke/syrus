import ContainerExecutionModel.WorkloadPolicy
import SyrusModel.Oracle.Protocol

namespace ContainerExecutionModel
namespace Conformance

open Lean SyrusModel.Oracle WorkloadPolicy

structure Input where
  policy : String
  read_only : Bool
  artifacts : Bool
  tool : Bool
  mcp : Bool
  deriving ToJson, FromJson

structure Output where
  accepted : Bool
  mounts : List String
  network : String
  drops_all_capabilities : Bool
  deriving ToJson, FromJson

def policyOf : String → Except String Policy
  | "grader" => pure .grader
  | "chat" => pure .chat
  | value => throw s!"unknown policy {value}"

def mountName : Mount → String
  | .workspace => "workspace" | .providerHome => "provider_home"
  | .readOnly => "read_only" | .artifacts => "artifacts"
  | .tool => "tool" | .mcp => "mcp"

def answer (i : Input) : Except String Output := do
  let policy ← policyOf i.policy
  let input : WorkloadPolicy.Input := ⟨policy, i.read_only, i.artifacts, i.tool, i.mcp⟩
  match launch input with
  | none => pure ⟨false, [], if policy == .grader then "none" else "dedicated", true⟩
  | some out => pure ⟨true, out.mounts.map mountName,
      if out.network == .none then "none" else "dedicated",
      out.dockerDropsAll && out.brokerDropsAll⟩

def bools : List Bool := [false, true]
def inputs : List Input := ["grader", "chat"].flatMap fun policy =>
  bools.flatMap fun ro => bools.flatMap fun artifacts => bools.flatMap fun tool =>
    bools.map fun mcp => ⟨policy, ro, artifacts, tool, mcp⟩

def model : Model := Model.ofPartial "container_execution_workload_policy" .fixture answer inputs
def models : List Model := [model]

#guard model.fixtureInputs.length == 32
#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Conformance
end ContainerExecutionModel
