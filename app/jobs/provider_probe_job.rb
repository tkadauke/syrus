# Runs one provider probe on whichever worker serves its OS queue
# (ProviderProbes::WorkerQueue). The queue is chosen at enqueue time.
class ProviderProbeJob < ApplicationJob
  queue_as :runs

  def perform(probe_id)
    probe = ProviderProbe.find_by(id: probe_id)
    return unless probe

    ProviderProbes::Runner.new(probe).call
  end
end
