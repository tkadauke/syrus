module PendingActions
  class SubmitChatFeedback < Base
    action_key "submit_chat_feedback"
    requires_chat_session!

    def execute
      job = action_job
      if BlockedImplementationFeedback.applicable?(job)
        progress!("Retrying #{job.slug}'s blocked implementation with this feedback...")
        return BlockedImplementationFeedback.retry!(job, feedback: payload.fetch("feedback"))
      end


      if job.failed?
        progress!("Saving feedback for #{job.slug}'s recovery...")
        return job.job_chat_feedbacks.create!(
          feedback: payload.fetch("feedback"),
          status: "pending",
          chat_session: chat_session,
          metadata: { "feedback_source" => payload["feedback_source"] }.compact
        )
      end

      progress!("Creating feedback workflow for #{job.slug}...")
      result = ChatFeedbackSubmission.call(
        job: job,
        feedback: payload.fetch("feedback"),
        allowed_states: %w[implemented approved],
        chat_session: chat_session,
        media: Array(payload["media"]),
        extra_artifacts: { "feedback_source" => payload["feedback_source"] }.compact
      )
      raise ArgumentError, result.error unless result.success?

      result.workflow
    end

    def execution_label
      "Submitting chat feedback..."
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
      errors.add(:payload, "feedback is required") if payload["feedback"].to_s.strip.blank?
    end

    def action_detail
      "job_id: #{payload["job_id"]}"
    end

    def presentation_label
      "Submit feedback on #{presentation_job_slug}"
    end

    def presentation_detail
      payload["feedback"].presence
    end
  end
end
