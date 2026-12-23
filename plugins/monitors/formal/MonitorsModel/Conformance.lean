import MonitorsModel.LooseningApproval
import SyrusModel.Oracle.Protocol

/-!
# The monitors decisions as oracle models (formal/ORACLE.md)

Served by `monitors_oracle` (`MonitorsModel.Oracle`). Each model's answer is the
model's own definition; `formal/regenerate-fixtures` writes
`plugins/monitors/formal/fixtures/<name>.json`, which the specs under
`plugins/monitors/spec/formal/` compare with the Ruby.
-/

namespace MonitorsModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `loosening_approval`: `Diff`, `RuleService#update_monitor` and `#decide` -/

/-- The six loosening kinds a change carries, `LooseningApproval.Change`. -/
structure ChangeJ where
  assertion_removed : Bool
  step_removed : Bool
  deadline_widened : Bool
  latency_widened : Bool
  assertion_relaxed : Bool
  step_disabled_without_expiry : Bool
  deriving ToJson, FromJson, BEq

def ChangeJ.change (c : ChangeJ) : LooseningApproval.Change :=
  ⟨c.assertion_removed, c.step_removed, c.deadline_widened, c.latency_widened,
   c.assertion_relaxed, c.step_disabled_without_expiry⟩

/-- A change, then decisions in order: `approve` or `reject`. -/
structure LooseningApprovalInput where
  change : ChangeJ
  decisions : List String
  deriving ToJson, FromJson, BEq

structure LooseningApprovalOutput where
  /-- Whether the change loosens a check (`Diff::Result#loosening?`). -/
  loosening : Bool
  /-- The saved version's approval state before any decision. -/
  initial : String
  /-- Whether the version is the monitor's current one after the decisions. -/
  current : Bool
  deriving ToJson, FromJson

def approvalName : LooseningApproval.Approval → String
  | .notRequired => "not_required"
  | .pending => "pending"
  | .approved => "approved"
  | .rejected => "rejected"

def decisionTable : List (Bool × String) := [(true, "approve"), (false, "reject")]

def looseningApprovalAnswer (i : LooseningApprovalInput) : Except String LooseningApprovalOutput := do
  let ds ← i.decisions.mapM fun name => enumFromJson "decision" decisionTable (toJson name)
  let c := i.change.change
  pure {
    loosening := LooseningApproval.loosening c
    initial := approvalName (LooseningApproval.initialState (LooseningApproval.loosening c))
    current := LooseningApproval.isCurrent c ds
  }

/-- Every combination of the six kinds. -/
def allChanges : List ChangeJ :=
  let bs := [false, true]
  bs.flatMap fun a => bs.flatMap fun b => bs.flatMap fun c => bs.flatMap fun d =>
    bs.flatMap fun e => bs.map fun f => ⟨a, b, c, d, e, f⟩

/-- No decision, each decision alone and every ordered pair. -/
def decisionSequences : List (List String) :=
  [[], ["approve"], ["reject"], ["approve", "approve"], ["approve", "reject"],
   ["reject", "approve"], ["reject", "reject"]]

def looseningApprovalCases : List LooseningApprovalInput :=
  allChanges.flatMap fun c => decisionSequences.map fun ds => ⟨c, ds⟩

def looseningApproval : Model :=
  Model.ofPartial "loosening_approval" .fixture looseningApprovalAnswer looseningApprovalCases

def models : List Model := [looseningApproval]

end Conformance
end MonitorsModel
