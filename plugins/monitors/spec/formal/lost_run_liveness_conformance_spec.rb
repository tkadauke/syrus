require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"

# Conformance for LostRunLiveness.lean. A worker has disappeared without the
# job's rescue running; the real scheduler tick and a manual request then race
# on separate connections. The sweep must free the slot before either request
# can replace it, and the unique in-flight constraint decides the launch race.
RSpec.describe "monitor lost-run liveness model conformance", :ci_only, :monitors do
  self.use_transactional_tests = false

  it "sweeps a SIGKILLed run before overlapping scheduled and manual launches" do
    monitor = create_monitor_with_version
    lost = create_run(monitor, state: "running", trigger: "manual", worker_hostname: "killed-worker")
    outcomes = Queue.new
    writers = [
      lambda do |barrier|
        barrier.wait(:launch_after_sigkill)
        Monitors::SchedulerTickJob.perform_now
      end,
      lambda do |barrier|
        barrier.wait(:launch_after_sigkill)
        outcomes << Monitors::RunLauncher.new.call(Monitors::Monitor.find(monitor.id), trigger: "manual")
      end
    ]
    cleanup = lambda do
      Monitors::Run.where(monitor_id: monitor.id).delete_all
      monitor.update_column(:current_version_id, nil)
      Monitors::MonitorVersion.where(monitor_id: monitor.id).delete_all
      target = monitor.target
      Monitors::Monitor.where(id: monitor.id).delete_all
      Monitors::Target.where(id: target.id).delete_all
    end

    run_concurrent_writers(writers, cleanup:) do
      expect(lost.reload).to be_interrupted
      expect(Monitors::Run.in_flight.where(monitor_id: monitor.id).count).to eq(1)
      expect(outcomes.pop).to be_a(Monitors::Result)
    end
  end
end
