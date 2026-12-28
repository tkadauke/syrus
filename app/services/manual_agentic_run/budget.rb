module ManualAgenticRun
  # Shared by the provider event sink and the process stop callback. The
  # callback terminates the process group even if the agent goes silent.
  class Budget
    SECONDS = 15.minutes.to_i
    TOOL_CALLS = 100

    def self.for(run)
      return unless AgentRole.for_step_kind(run.step.kind) == AgentRole::WORKFLOW_BREAK_GLASS_REPAIR

      new(started_at: run.started_at || Time.current, calls: run.job_logs.where(kind: "tool_call").count)
    end

    def initialize(started_at:, calls:)
      @deadline = started_at + SECONDS
      @calls = calls
    end

    def seconds_left = (@deadline - Time.current).ceil
    def exhausted? = seconds_left <= 0 || @calls >= TOOL_CALLS

    def wrap(sink)
      lambda do |chunk, **metadata|
        @calls += 1 if metadata[:kind].to_s == "tool_call"
        sink.call(chunk, **metadata)
      end
    end

    def check!(timed_out: false)
      return unless timed_out || exhausted?

      limit = timed_out || seconds_left <= 0 ? "time" : "tool_calls"
      raise Steps::Base::StepFailed.new("Break-glass repair budget exhausted (#{limit})",
        problem_code: :repair_budget_exhausted, evidence: { limit: limit, tool_calls: @calls, seconds: SECONDS })
    end
  end
end
