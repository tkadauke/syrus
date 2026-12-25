module Monitors
  module Investigations
    # Hears that an investigation Job ended. An investigation that ends without
    # a reported verdict has failed: its Job failed, or closed without the agent
    # ever submitting one. The investigation is marked failed and handed to the
    # operator, once; it is never retried. Both events carry the state and the
    # closure reason as typed values, so nothing here reads a message.
    class Subscribers
      include Syrus::Host::DomainSubscriber

      def self.subscriptions
        { "job.state_changed" => :on_job_state_changed, "job.closed" => :on_job_closed }
      end

      def self.on_job_state_changed(event)
        fail_unreported(event[:job_id], "job_failed") if event[:state].to_s == "failed"
      end

      def self.on_job_closed(event)
        fail_unreported(event[:job_id], "job_closed_without_verdict")
      end

      def self.fail_unreported(job_id, code)
        investigation = Investigation.find_by(job_id: job_id)
        return unless investigation

        failed = investigation.with_lock do
          next false unless investigation.started?

          investigation.update!(state: "failed", failure_code: code)
          true
        end
        Escalation.new.call(investigation, "failed") if failed
      rescue StandardError => error
        Rails.logger.error("[Monitors::Investigations] job #{job_id}: #{error.class}: #{error.message}")
      end
    end
  end
end
