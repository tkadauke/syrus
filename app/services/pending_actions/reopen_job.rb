module PendingActions
  class ReopenJob < Base
    action_key "reopen_job"
    availability_operation :reopen

    def execute
      job = action_user_job
      raise ArgumentError, "Job isn't closed." unless job.may_reopen?

      progress!("Reopening #{job.slug}...")
      failed = !Job::SUCCESSFUL_CLOSURE_REASONS.include?(job.closure_reason)
      job.reopen!
      job.save!
      Syrus::Events.publish("job.reopened", job_id: job.id, user_id: user.id, failed: failed)
      job
    end

    def execution_label
      "Reopening job..."
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
    end

    def action_detail
      "job_id: #{payload["job_id"]}"
    end

    def presentation_label
      "Reopen #{presentation_job_slug}"
    end
  end
end
