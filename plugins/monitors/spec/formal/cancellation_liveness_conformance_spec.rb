require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"
require_relative "../support/monitor_process"

# Forces cancellation to race with a runner that is already inside a step.
# The fake ProcessRunner represents a child that cannot finish that step: its
# only way out is the stop callback that the real ProcessRunner polls.
RSpec.describe "monitor cancellation liveness conformance", :ci_only, :monitors do
  include MonitorProcess
  self.use_transactional_tests = false

  after do
    Monitors::Run.delete_all
    Monitors::MonitorVersion.delete_all
    Monitors::Monitor.delete_all
    Monitors::Target.delete_all
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  def exercise_request(kind)
    monitor = create_monitor_with_version
    run = create_run(monitor, state: "running")
    shared_barrier = nil

    stub_monitor_process do |options|
      shared_barrier.wait(:step_in_flight)
      shared_barrier.wait(:cancellation_committed)
      expect(options.fetch(:stop_requested).call).to be(true), "runner did not observe committed cancellation"
    end

    run_concurrent_writers([
      lambda do |barrier|
        shared_barrier = barrier
        Monitors::RunChannel.new(Monitors::Run.find(run.id), worker_hostname: "worker-1").call
      end,
      lambda do |barrier|
        barrier.wait(:step_in_flight)
        rules = Monitors::RuleService.new
        outcome = if kind == :cancel
          rules.cancel_run(Monitors::Run.find(run.id))
        else
          pending = rules.set_monitor_enabled(Monitors::Monitor.find(monitor.id), enabled: false, reason: "maintenance")
          expect(pending).to be_ok
          rules.approve(pending.value.version, actor: nil)
        end
        expect(outcome).to be_ok
        barrier.wait(:cancellation_committed)
      end
    ], timeout: 60)

    expect(run.reload).to be_interrupted
    expect(run.interruption_reason).to eq("cancel_requested")
    expect(run.finished_at).to be_present
    expect(run.step_results).to be_empty
  end

  it "ends the in-flight step after a direct cancellation request" do
    exercise_request(:cancel)
  end

  it "ends the in-flight step when its monitor is disabled" do
    exercise_request(:disable)
  end
end
