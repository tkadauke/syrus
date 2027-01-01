module Mcp::Tools
  # A reviewer that cannot or will not perform a review says so with the
  # `declined` verdict instead of a `needs_work` that asks for nothing. A
  # decline records no review evidence: to the review Step it is a review
  # that never produced a verdict, so the retry goes to another provider the
  # review's routing names (RetryFailedStepEnqueuer), and a second miss ends
  # the review as unavailable. Without this verdict a declining reviewer
  # could only submit `needs_work`, and its refusal became a repair request
  # that no implementer can satisfy.
  module ReviewDecline
    VERDICT = "declined".freeze
    ARTIFACT_KEY = "review_declined".freeze

    def self.record!(run, tool:, reason:)
      run.with_lock do
        run.update!(artifacts: run.artifacts.to_h.merge(ARTIFACT_KEY => reason.truncate(2_000)))
      end
      Mcp::Tools.write_log(run, "[mcp] #{tool} received: #{VERDICT}")
      MCP::Tool::Response.new([ { type: "text", text: "Recorded. Syrus will route this review to another reviewer; end the review now." } ])
    end

    def self.declined?(run) = run.artifacts.to_h[ARTIFACT_KEY].present?
  end
end
