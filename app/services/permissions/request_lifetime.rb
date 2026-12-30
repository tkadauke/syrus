module Permissions
  # A delegated turn can be displayed in a different chat from the one
  # executing the call. A Run belongs to its Job for the entire lease.
  module RequestLifetime
    module_function

    def chat_id(request)
      request.origin_type == "ChatSession" ? request.origin_id : request.chat_session_id
    end

    def job_id(request)
      return request.origin_id if request.origin_type == "Job"
      request.origin&.job_id if request.origin_type == "Run"
    end

    def active?(request)
      return false unless request.origin && request.subject
      return false if request.checkpoint_state.present? && request.checkpoint_state != "waiting"
      return false if request.origin_type == "Run" && request.origin.terminal?
      return false if request.origin_type == "ChatSession" && request.origin.deleted_at?
      return false if request.origin_type == "Job" && request.origin.state.in?(Job::TERMINAL_STATES)
      return false if request.origin_type == "Run" && !Job.open_threads.exists?(id: request.origin.job_id)

      true
    end
  end
end
