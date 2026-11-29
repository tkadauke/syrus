# Recurring (no args): fans out to every live worker that can run iOS
# simulators, on that host's own `worker-<hostname>` queue, so each host
# checks its own simulators (IosSimulatorReaper). Passing "host" is that leg.
class IosSimulatorReapJob < ApplicationJob
  include SkipIfPending

  queue_as :cleanup

  def perform(mode = nil)
    return IosSimulatorReaper.call if mode == "host"

    simulator_hosts.each do |hostname|
      self.class.set(queue: WorkerStorageIdentity.dispatch_queue_name(hostname: hostname)).perform_later("host")
    end
  end

  private

  def simulator_hosts
    InstanceVersion.fresh.where(role: "worker").select do |instance|
      Array(WorkerCapabilities.normalize(instance.capabilities)["runtime"]).map(&:to_s).include?("ios_simulator")
    end.map(&:hostname).uniq
  end
end
