module LiveActivities
  class State
    STATES = {
      "triaging" => "Queued", "backlog" => "Queued", "queued" => "Queued",
      "running" => "Running", "implemented" => "Review", "approved" => "Landing",
      "landing" => "Landing", "closed" => "Completed"
    }.freeze

    def self.for(job)
      return Blocked.new(job) if job.start_blocked_reason.present?
      if job.state == "closed" && job.closure_reason.present? && !Job::SUCCESSFUL_CLOSURE_REASONS.include?(job.closure_reason)
        return Failed.new(job)
      end

      new(job)
    end

    def initialize(job) = @job = job
    def phase = STATES.fetch(@job.state, "Working")
    def outcome = (@job.state == "closed") ? "completed" : nil
    def terminal? = @job.state == "closed"

    class Blocked < State
      def phase = "Blocked"
      def outcome = "blocked"
      def terminal? = false
    end

    class Failed < State
      def phase = "Finished"
      def outcome = "failed"
      def terminal? = true
    end
  end
end
