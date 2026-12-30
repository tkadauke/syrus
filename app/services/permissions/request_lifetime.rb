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

    def preload_jobs(requests)
      runs = requests.filter_map { |request| request.origin if request.origin_type == "Run" }
      ActiveRecord::Associations::Preloader.new(records: runs, associations: :job).call if runs.any?
    end

    def active?(request)
      return false unless request.origin && request.subject
      return false if request.checkpoint_state.present? && request.checkpoint_state != "waiting"
      return false if request.origin_type == "ChatSession" && request.origin.deleted_at?
      return false if request.origin_type == "Job" && request.origin.state.in?(Job::TERMINAL_STATES)
      if request.origin_type == "Run"
        return false if request.origin.terminal?

        job = request.origin.job
        return false if !job || job.state.in?(Job::TERMINAL_STATES)
      end

      true
    end
  end
end
