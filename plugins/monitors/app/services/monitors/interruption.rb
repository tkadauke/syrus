module Monitors
  # Ends runs that lost their worker or their runner. An interrupted run is not
  # a failure: it never counts towards an incident (Run#counts_as_failure?).
  class Interruption
    # Interrupts one in-flight run. Returns whether it changed the run.
    def self.interrupt!(run, reason:)
      run.with_lock do
        next false unless run.in_flight?

        run.interruption_reason = reason.to_s
        run.record_interruption!
      end
    end

    # Interrupts every in-flight run the instance can no longer account for and
    # returns them: running runs on a worker that is gone, running runs whose
    # runner has been silent past the stall limit, and queued runs that waited
    # past the deadline (no capable worker, or none picked them up).
    def self.sweep!(now: Time.current)
      live = Syrus::Host::InstanceWorkers.fresh.pluck(:hostname)
      running = Run.where(state: "running")
      lost = live.empty? ? running : running.where(worker_hostname: nil).or(running.where.not(worker_hostname: live))
      stalled = Run.where(state: "running").where(last_heartbeat_at: ...(now - (RunSettings::STALL_SECONDS * 2)))
      waited = Run.where(state: "queued").where(queued_at: ...(now - RunSettings::QUEUE_DEADLINE))

      interrupted = lost.filter_map { |run| run if interrupt!(run, reason: "worker_lost") }
      interrupted += stalled.filter_map { |run| run if interrupt!(run, reason: "runner_stalled") }
      interrupted + waited.filter_map { |run| run if interrupt!(run, reason: queue_reason(run)) }
    end

    # A worker came back up: whatever it was running is gone.
    def self.worker_restarted!(hostname)
      Run.where(state: "running", worker_hostname: hostname).filter_map { |run| run if interrupt!(run, reason: "worker_lost") }
    end

    def self.queue_reason(run)
      RunCapabilities.capable_hostnames(run.required_capabilities).empty? ? "no_capable_worker" : "not_dispatched"
    end
  end
end
