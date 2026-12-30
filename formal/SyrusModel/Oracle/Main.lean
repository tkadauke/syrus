import SyrusModel.Oracle.Kernel
import SyrusModel.Oracle.Decisions
import SyrusModel.Oracle.Gates
import SyrusModel.Oracle.Sampled
import SyrusModel.Oracle.Simulated
import SyrusModel.Oracle.BackfillD
import SyrusModel.Oracle.BackfillG
import SyrusModel.Oracle.BackfillF
import SyrusModel.Oracle.BackfillI
import SyrusModel.Oracle.ProbeWait
import SyrusModel.Oracle.RepairLadder
import SyrusModel.Oracle.BackfillE
import SyrusModel.Oracle.BackfillJ
import SyrusModel.Oracle.BackfillL
import SyrusModel.Oracle.BackfillH
import SyrusModel.Oracle.BackfillM
import SyrusModel.Oracle.BackfillN
import SyrusModel.Oracle.BackfillP
import SyrusModel.Oracle.BackfillO
import SyrusModel.Oracle.BackfillQ
import SyrusModel.Oracle.BackfillR
import SyrusModel.Oracle.JobStateReapproval
import SyrusModel.SmartDecision
import SyrusModel.ScopeMatching
import SyrusModel.Oracle.GithubCredentialIdentity
import SyrusModel.Oracle.ImagePullability
import SyrusModel.Oracle.ServedPreviewAuthority
import SyrusModel.Oracle.BackfillS
import SyrusModel.Oracle.AppApiInvocationScope
import SyrusModel.Oracle.WorkflowSuccess
import SyrusModel.Oracle.BackfillT
import SyrusModel.Oracle.LandingReclassification

/-!
# `syrus_oracle`: the core package's oracle executable

Serves every core model with a conformance oracle over the shared command
line (`SyrusModel.Oracle.run`, formal/ORACLE.md). Plugin packages build their
own `<plugin>_oracle` and are never listed here.

This module defines `main`, so no library root imports it.
-/

namespace SyrusModel
namespace Oracle

/-- The core models this oracle serves. -/
def coreModels : List Model := kernelModel :: decisionModels ++ gateModels ++ sampledModels ++ simulatedModels ++ backfillDModels ++ backfillGModels ++ backfillFModels ++ backfillEModels ++ backfillIModels ++ repairLadderModels ++ probeWaitModels ++ backfillJModels ++ backfillLModels ++ backfillHModels ++ backfillMModels ++ backfillNModels ++ backfillPModels ++ backfillOModels ++ backfillQModels ++ backfillRModels ++ backfillSModels ++ backfillTModels ++ landingReclassificationModels ++ jobStateReapprovalModels ++ githubCredentialIdentityModels ++ imagePullabilityModels ++ servedPreviewAuthorityModels ++ appApiInvocationScopeModels ++ workflowSuccessModels ++ [SyrusModel.SmartDecision.Oracle.model, SyrusModel.ScopeMatching.Oracle.model]

end Oracle
end SyrusModel

def main (args : List String) : IO UInt32 :=
  SyrusModel.Oracle.run SyrusModel.Oracle.coreModels args
