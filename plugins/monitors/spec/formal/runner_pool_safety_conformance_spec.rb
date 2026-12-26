require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"

# Conformance for RunnerPoolSafety.lean. Duplicate deliveries reach the claim
# together, but only one may open a channel for the run. The first channel
# starts execution; a duplicate channel would be refused and then interrupt
# the executor that is still active.
RSpec.describe "monitor runner-pool safety model conformance", :ci_only, :monitors do
  self.use_transactional_tests = false

  it "gives duplicate jobs for one run to exactly one executor" do
    monitor = create_monitor_with_version
    run = create_run(monitor)
    hostname = "runner-pool-#{SecureRandom.hex(4)}"
    register_worker(hostname)
    channels = Queue.new
    first_started = Queue.new
    release_first = Queue.new
    ordinal = 0
    ordinal_lock = Mutex.new

    allow(Monitors::RunChannel).to receive(:new) do |claimed_run, worker_hostname:|
      number = ordinal_lock.synchronize { ordinal += 1 }
      channels << number
      Class.new do
        define_method(:initialize) do |run_record, hostname, position, started, release|
          @run_record = run_record
          @hostname = hostname
          @position = position
          @started = started
          @release = release
        end

        define_method(:call) do
          @started.pop if @position != 1
          result = Monitors::RunnerApi.new(@run_record, worker_hostname: @hostname).start
          if @position == 1
            @started << true
            @release.pop
          elsif !result.ok?
            Monitors::Interruption.interrupt!(@run_record, reason: "runner_exited")
            @release << true
          end
        end
      end.new(claimed_run, worker_hostname, number, first_started, release_first)
    end

    writers = 2.times.map do
      lambda do |barrier|
        barrier.wait(:duplicate_delivery)
        described_class = Monitors::ExecuteRunJob
        described_class.perform_now(run.id, hostname: hostname)
        release_first << true if release_first.empty?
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

    run_concurrent_writers(writers, cleanup:, timeout: 8) do
      release_first << true if release_first.empty?
      expect(channels.size).to eq(1)
      expect(run.reload).to be_running
    end
  end
end
