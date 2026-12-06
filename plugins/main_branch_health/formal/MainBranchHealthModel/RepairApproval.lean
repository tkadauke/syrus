/-!
# Main branch repair auto-approval waits for a person on an evidence warning

`MainBranchRepairAutoApprover#call` approves a main branch repair Job when the
repository allows it, the Job is implemented and may be approved. Core's
`EvidenceHold.lean` (NY56 B) holds every rule's approval while a
`visual_review_blocked_evidence` warning is pending; this approver is a rule
(it approves `via: auto_rule`), so it asks the host
(`WorkflowWarnings.holds_automation?`) and declines with
`evidence_warning_pending`.

Proved over every combination of its inputs: it approves only with no pending
warning (`no_approval_while_pending`), and the warning is the only new reason
to decline (`declines_only_for_warning`). Before, it approved past the warning
(`before_approves_past_warning`).
-/

namespace MainBranchHealthModel
namespace RepairApproval

structure In where
  repair : Bool
  enabled : Bool
  implemented : Bool
  approvable : Bool
  warningPending : Bool
  deriving DecidableEq, Repr

/-- The skip reason, or `none` when it approves. -/
def decide (i : In) : Option String :=
  if !i.repair then some "not_main_branch_repair"
  else if !i.enabled then some "setting_disabled"
  else if !i.implemented then some "not_implemented"
  else if !i.approvable then some "not_approvable"
  else if i.warningPending then some "evidence_warning_pending"
  else none

def decideBefore (i : In) : Option String :=
  decide { i with warningPending := false }

def bools : List Bool := [true, false]

def ins : List In :=
  bools.flatMap fun a => bools.flatMap fun b => bools.flatMap fun c => bools.flatMap fun d =>
    bools.map fun e => ⟨a, b, c, d, e⟩

theorem no_approval_while_pending :
    ins.all (fun i => !i.warningPending || (decide i).isSome) = true := by native_decide

theorem declines_only_for_warning :
    ins.all (fun i => decide i == decideBefore i ||
      (decide i == some "evidence_warning_pending" && decideBefore i == none)) = true := by native_decide

theorem before_approves_past_warning :
    decideBefore ⟨true, true, true, true, true⟩ = none := by native_decide

end RepairApproval
end MainBranchHealthModel
