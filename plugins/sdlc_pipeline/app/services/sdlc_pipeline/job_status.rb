module SdlcPipeline
  # Keep the resolver's inputs independent of stage placement and delivery evidence.
  module JobStatus
    module_function

    def live(job, work_status)
      payload = { state: job.state, manual_paused: job.manual_paused?, work_status: work_status }
      payload[:closure_reason] = job.closure_reason if job.state == "closed"
      payload
    end

    def at(transitions, time)
      previous = transitions.reverse_each.find { |event| event.created_at <= time }
      state = previous&.to_state || transitions.first&.from_state || "unknown"
      metadata = previous&.metadata || {}
      fields(state, metadata["closure_reason"], metadata["landing_failure_reason"])
    end

    def fields(state, reason, landing_failure)
      payload = { state: state }
      if state == "closed"
        payload[:closure_reason] = reason
        if Syrus::Host::Jobs.successful_closure_reasons.include?(reason) && !Syrus::Host::Epic::SUCCESSFUL_JOB_CLOSURE_REASONS.include?(reason)
          payload[:work_status] = { state: state, outcome: "success" }
        end
      elsif landing_failure.present?
        payload[:work_status] = { state: state, blocker: "landing_failed" }
      end
      payload
    end
  end
end
