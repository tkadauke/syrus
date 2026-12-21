import SyrusModel.JobStateReapproval
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle
namespace JobStateReapprovalOracle

open Lean

deriving instance ToJson, FromJson for JobStateReapproval.Input

structure Output where
  successful_publication : Bool
  landing_blocker_with_bound_approval : Bool
  plans_approved : Bool
  restores_approved : Bool
  deriving ToJson, FromJson

def answer (i : JobStateReapproval.Input) : Output :=
  { successful_publication := JobStateReapproval.successfulPublication i
    landing_blocker_with_bound_approval := JobStateReapproval.landingBlockerWithBoundApproval i
    plans_approved := JobStateReapproval.plansApproved i
    restores_approved := JobStateReapproval.restoresApproved i }

def bools : List Bool := [false, true]

def cases : List JobStateReapproval.Input :=
  bools.flatMap fun pair => bools.flatMap fun blocker => bools.flatMap fun approval =>
    bools.flatMap fun ready => bools.flatMap fun head => bools.flatMap fun publication =>
      bools.flatMap fun reviews =>
        bools.map fun validAtApply => ⟨pair, blocker, approval, ready, head, publication, reviews, validAtApply⟩

def model : Model := Model.ofFn "job_state_reapproval" .fixture answer cases

#guard cases.length == 256

end JobStateReapprovalOracle

def jobStateReapprovalModels : List Model := [JobStateReapprovalOracle.model]

end Oracle
end SyrusModel
