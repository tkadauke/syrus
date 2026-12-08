module PendingActions
  class ApproveJob < Base
    action_key "approve_job"

    def execute
      job = action_permitted_job
      progress!("Approving #{job.slug}...")
      result = Jobs::ApprovalCommand.call(job:, user: user)
      raise ArgumentError, "approval is temporarily blocked by database contention; retry" if result.retryable?
      result.job
    end

    def execution_label
      "Approving job..."
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
    end

    def action_detail
      "job_id: #{payload["job_id"]}"
    end

    def presentation_label
      "Approve #{presentation_job_slug}"
    end

    private

    def action_permitted_job
      (user.admin? ? Job.all : user.jobs).find(payload.fetch("job_id"))
    end
  end
end
