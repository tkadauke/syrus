class LandingApprovalGate
  def self.all_satisfied?(jobs, policy:)
    return jobs.all? { |job| satisfied?(job, policy:) } if policy.approval_configured?

    approvals = JobApproval.where(job_id: jobs.map(&:id)).group_by(&:job_id)
    jobs.all? { |job| satisfied?(job, policy:, approvals: approvals.fetch(job.id, [])) }
  end

  # Re-verify approval at landing time because repository access, recorded
  # approvals, or the configured delivery policy may have changed after the
  # Job entered :approved. Auto-rule approvals carry their intent in
  # approved_via/approval_evidence rather than JobApproval rows.
  #
  # A Job with no recorded approval never satisfies it, whatever its state
  # says: a landing started for one is bound to fail AutoMergeGate's "PR is
  # not approved" after it has taken the landing slot.
  def self.satisfied?(job, policy: nil, approvals: nil)
    return false unless job.approval_recorded?
    return true if job.approved_via_auto_rule?
    policy ||= DeliveryPolicy.for(repository: job.repository)
    return policy.job_approval_satisfied?(job) if policy.approval_configured?
    if approvals
      return true if approvals.empty?

      return ReviewPolicies.for(job.repository.review_policy).new(job, approvals:).satisfied?
    end
    return true unless job.job_approvals.exists?

    job.approval_satisfied?
  end
end
