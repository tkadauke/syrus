module Monitors
  # Hears about the Jobs investigations run as. A Job that ends without a
  # report fails its investigation (Investigations::JobOutcome).
  class Subscribers
    include Syrus::Host::DomainSubscriber

    def self.subscriptions
      {
        "job.state_changed" => :on_job_state_changed,
        "job.closed" => :on_job_closed,
        "job.runaway_stopped" => :on_job_runaway_stopped
      }
    end

    def self.on_job_state_changed(event)
      Investigations::JobOutcome.state_changed(job_id: event[:job_id], state: event[:state])
    end

    def self.on_job_closed(event)
      Investigations::JobOutcome.state_changed(job_id: event[:job_id], state: "closed")
    end

    def self.on_job_runaway_stopped(event)
      Investigations::JobOutcome.runaway_stopped(job_id: event[:job_id])
    end
  end
end
