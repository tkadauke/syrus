require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"
require_relative "../support/monitor_process"

# Conformance for RunnerPoolSafety.lean. Duplicate deliveries reach the claim
# together, but only one may open a channel for the run. The first channel
# starts execution; a duplicate channel would be refused and then interrupt
# the executor that is still active.
RSpec.describe "monitor runner-pool safety model conformance", :ci_only, :monitors do
  include MonitorProcess
  self.use_transactional_tests = false

  it "gives duplicate jobs for one run to exactly one executor" do
    monitor = create_monitor_with_version
    run = create_run(monitor)
    hostname = "runner-pool-#{SecureRandom.hex(4)}"
    register_worker(hostname)
    channels = Queue.new
    release_first = Queue.new
    active = Queue.new
    stub_monitor_process do |options|
      channels << true
      start_monitor_process(options)
      expect(channels.size).to eq(1), "duplicate delivery started a second executor"
      release_first.pop
      active << Monitors::Run.find(run.id).state
    end

    writers = 2.times.map do
      lambda do |barrier|
        barrier.wait(:duplicate_delivery)
        Monitors::ExecuteRunJob.perform_now(run.id, hostname: hostname)
      ensure
        release_first << true
      end
    end
    cleanup = lambda do
      release_first << true if release_first.empty?
      Monitors::Run.where(id: run.id).delete_all
      monitor.update_column(:current_version_id, nil)
      Monitors::MonitorVersion.where(monitor_id: monitor.id).delete_all
      target = monitor.target
      Monitors::Monitor.where(id: monitor.id).delete_all
      Monitors::Target.where(id: target.id).delete_all
      InstanceVersion.where(hostname: hostname).delete_all
    end

    run_concurrent_writers(writers, cleanup:, timeout: 60) do
      release_first << true if release_first.empty?
      expect(channels.size).to eq(1)
      expect(active.pop(true)).to eq("running")
      expect(run.reload.interruption_reason).to eq("runner_exited")
    end
  end
end
