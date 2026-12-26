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
      return offer_again(run) unless can_take?(run, hostname) && claim_slot(run, hostname)

      RunChannel.new(run, worker_hostname: hostname).call
    end

    private

    def can_take?(run, hostname)
      worker = Syrus::Host::InstanceWorkers.fresh.find_by(hostname: hostname)
      required = RunCapabilities.required_for(run.execution_version)
      RunCapabilities.satisfied?(required, worker&.capabilities)
    end

    # Reserves one of this worker's runner slots before any process is spawned.
    # Every claimed run (queued with this worker set, or running) holds a slot.
    # The count and the claim happen under one lock, so concurrent jobs cannot
    # all see the same free slot.
    def claim_slot(run, hostname)
      Syrus::Host::PluginRecords.ensure!("monitors").with_lock do
        held = Run.where(state: %w[queued running], worker_hostname: hostname).where.not(id: run.id).count
        next false unless held < RunSettings.pool_size

        Run.where(id: run.id, state: "queued", worker_hostname: [ nil, hostname ]).update_all(worker_hostname: hostname) == 1
      end
    end

    def offer_again(run)
      self.class.set(wait: RunSettings::REQUEUE_DELAY).perform_later(run.id)
    end
  end
end
