module Invariants
  # Approved and landing work carries a recorded approval.
  #
  # `approved` and `landing` mean a person (or a rule a person configured, or a
  # GitHub review) said "ship it", and the Job records which and when in
  # `approved_via` and `approved_at`. A Job in either state without that record
  # cannot pass the landing gates: LandingApprovalGate refuses to dispatch it,
  # and a landing that was already running fails AutoMergeGate's "PR is not
  # approved" after holding the landing slot. Withdrawing an approval moves the
  # Job to :implemented, so this must never be true.
  #
  # Detection only: it does not unapprove or re-approve the Job.
  class ApprovalBacking < Base
    JOB_STATES = %w[approved landing].freeze

    def violations
      unrecorded = Job.where(state: JOB_STATES).where("approved_at IS NULL OR approved_via IS NULL")
      scope.restrict(unrecorded).order(:id).map do |job|
        missing = []
        missing << "approved_at" if job.approved_at.blank?
        missing << "approved_via" if job.approved_via.blank?

        violation(
          severity: :critical,
          subject_type: "Job",
          subject_id: job.id,
          since: job.updated_at,
          message_params: { job: job.slug, state: job.state, missing: missing.join(", ") },
          affected_ids: { job_ids: [ job.id ] },
          details: {
            job: job_ref(job),
            missing: missing,
            approved_at: iso(job.approved_at),
            approved_via: job.approved_via,
            approved_by_user_id: job.approved_by_user_id,
            approval_withdrawn_at: iso(job.approval_withdrawn_at)
          }
        )
      end
    end
  end
end
