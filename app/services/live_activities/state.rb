module LiveActivities
  class State
    PHASES = {
      "backlog" => "Backlog", "needs_triage" => "Needs triage", "triaging" => "Triaging",
      "blocked_by_epic" => "Blocked", "queued" => "Queued", "running" => "Running",
      "implemented" => "Implemented", "coding" => "Coding", "failed" => "Failed",
      "no_change_needed" => "No change needed", "approved" => "Approved",
      "landing" => "Landing", "closed" => "Closed"
    }.freeze
    TERMINAL = %w[failed no_change_needed closed].freeze

    def initialize(job, now: Time.current)
      @job = job
      @now = now
    end

    def as_json
      {
        phase: blocked? ? "Blocked" : PHASES.fetch(@job.state, "In progress"),
        outcome: outcome,
        started_at: started_at.iso8601,
        updated_at: @now.iso8601,
        terminal: terminal?
      }.compact
    end

    def terminal? = TERMINAL.include?(@job.state)

    private

    def blocked? = @job.needs_attention? || @job.state == "blocked_by_epic"
    def started_at = @job.workflows.minimum(:created_at) || @job.created_at
    def outcome
      return "Blocked" if blocked?
      return unless terminal?

      { "failed" => "Failed", "no_change_needed" => "No change needed", "closed" => "Completed" }.fetch(@job.state)
    end
  end
end
