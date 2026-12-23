require "socket"

module Monitors
  # Runs one queued monitor run on a worker: checks that this worker can take
  # it and has a free slot in its runner pool, then supervises the Node runner
  # until it ends. A worker that cannot take the run offers it again after a
  # short delay, so another worker can claim it; a run nobody claims in time is
  # interrupted by the sweep.
  class ExecuteRunJob < Syrus::Host::BackgroundJob
    queue_as :runs

    def perform(run_id, hostname: Socket.gethostname)
      run = Run.find_by(id: run_id)
      return unless run&.queued?

      Interruption.sweep!
      return unless run.reload.queued?
      return offer_again(run) unless can_take?(run, hostname)

      RunChannel.new(run, worker_hostname: hostname).call
    end

    private

    def can_take?(run, hostname)
      worker = Syrus::Host::InstanceWorkers.fresh.find_by(hostname: hostname)
      RunCapabilities.satisfied?(run.required_capabilities, worker&.capabilities) && slot_free?(hostname)
    end

    # Each running run is one Node process on this worker.
    def slot_free?(hostname)
      Run.where(state: "running", worker_hostname: hostname).count < RunSettings.pool_size
    end

    def offer_again(run)
      self.class.set(wait: RunSettings::REQUEUE_DELAY).perform_later(run.id)
    end
  end
end
