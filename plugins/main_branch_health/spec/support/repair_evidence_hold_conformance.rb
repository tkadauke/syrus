# Conformance (formal/ORACLE.md): the core evidence_hold fixture
# (EvidenceHold as shipped, every trace of four events plus the
# leftover-override traces) replayed with this plugin's rule-approval path:
# MainBranchRepairAutoApprover.call on a main branch repair Job whose
# repository auto-approves repairs. Core replays the complete fixture; this
# plugin replays the traces that exercise its rule-approval path through the
# shared "evidence hold conformance" examples.
#
# The replay is most of this plugin's suite, so it is split into the part
# files under spec/formal/repair_evidence_hold_conformance/, which parallel
# workers run side by side.
module MainBranchRepairEvidenceHoldReplay
  def self.cases
    FormalConformance.cases("evidence_hold").select do |example|
      example.fetch("events").include?("rule_approve")
    end
  end
end

RSpec.shared_context "main branch repair rule approval" do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, auto_merge_enabled: true, main_branch_repair_auto_approve: true) }

  def approvable_job
    Factories.job_record(
      user: user, repository: repository, issue_number: nil, issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      issue_body: "Fix the broken main branch.", kind: "direct", state: "implemented",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR, pr_number: 123,
      github_mergeable_state: "clean", mergeability_checked_at: Time.current
    )
  end

  def rule_approve(job, _grader_step)
    result = MainBranchRepairAutoApprover.call(job)
    result.approved? ? "approved" : result.reason
  end
end
