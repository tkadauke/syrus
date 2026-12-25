module Monitors
  module Investigations
    # What the end of an investigation's Job means for it. A Job that failed, was
    # stopped, or finished (or closed) without a verdict leaves the investigation
    # failed and the operator asked to decide; it is never started again. A Job
    # that reported keeps its report whatever happens to the Job afterwards.
    class JobOutcome
      # Job states that end the investigation without a report, and why.
      STATE_REASONS = {
        "failed" => "job_failed",
        "implemented" => "no_verdict",
        "no_change_needed" => "no_verdict",
        "closed" => "job_closed"
      }.freeze

      def self.state_changed(job_id:, state:)
        reason = STATE_REASONS[state.to_s]
        new.call(job_id, reason) if reason
      end

      def self.runaway_stopped(job_id:) = new.call(job_id, "runaway_stopped")

      def call(job_id, reason)
        investigation = Investigation.open_for_job(job_id).first
        return unless investigation

        investigation.with_lock do
          next unless investigation.record_failure!(reason)

          Alerts.investigation_escalated(investigation)
        end
      end
    end
  end
end
