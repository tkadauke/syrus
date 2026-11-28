class LandingApprovalGate
  # Re-verify approval at landing time because repository access, recorded
  # approvals, or the configured delivery policy may have changed after the
  # Job entered :approved. Auto-rule approvals carry their intent in
  # approved_via/approval_evidence rather than JobApproval rows.
  #
  # A Job with no recorded approval never satisfies it, whatever its state
  # says: a landing started for one is bound to fail AutoMergeGate's "PR is
  # not approved" after it has taken the landing slot.
  def self.satisfied?(job, policy: nil)
    return false unless job.approval_recorded?
    return true if job.approved_via_auto_rule?
    policy ||= DeliveryPolicy.for(repository: job.repository)
    return policy.job_approval_satisfied?(job) if policy.approval_configured?
    return true unless job.job_approvals.exists?

    job.approval_satisfied?
  end
end
