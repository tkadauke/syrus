require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"

# Forces cancellation to race with a runner that is already inside a step.
# The fake ProcessRunner represents a child that cannot finish that step: its
# only way out is the stop callback that the real ProcessRunner polls.
RSpec.describe "monitor cancellation liveness conformance", :ci_only, :monitors do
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
    process_result = instance_double(ProcessRunner::Result, silent_timed_out?: false)

    allow(Syrus::Host::ProcessRunner).to receive(:new) do |**arguments|
      instance_double(Syrus::Host::ProcessRunner).tap do |runner|
        allow(runner).to receive(:run) do
          shared_barrier.wait(:step_in_flight)
          Timeout.timeout(2) do
            Thread.pass until arguments.fetch(:stop_requested).call
          end
          process_result
        end
      end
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
      end
    ], timeout: 5)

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
