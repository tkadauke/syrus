require "rails_helper"
require_relative "../../support/monitor_definitions"
require_relative "../../support/monitor_runs"

RSpec.describe Monitors::SchedulerTickJob, :monitors do
  include ActiveJob::TestHelper

  let!(:monitor) { create_monitor_with_version }

  # The test cache is a null store, so give the throttle a real one.
  around do |example|
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original
  end

  it "starts the runs that are due" do
    expect { described_class.perform_now }.to change { Monitors::Run.where(monitor_id: monitor.id).count }.from(0).to(1)
  end

  it "sweeps a run lost to SIGKILL so scheduled and manual runs resume" do
    lost = create_run(monitor, state: "running", trigger: "manual", worker_hostname: "killed-worker")

    expect(Monitors::RunLauncher.new.call(monitor, trigger: "manual").codes).to eq([ :run_in_flight ])

    expect { described_class.perform_now }
      .to change { Monitors::Run.where(monitor_id: monitor.id, trigger: "schedule").count }.from(0).to(1)

    expect(lost.reload).to be_interrupted
    scheduled = Monitors::Run.where(monitor_id: monitor.id, trigger: "schedule").sole
    scheduled.update!(state: "passed")

    expect(Monitors::RunLauncher.new.call(monitor, trigger: "manual")).to be_ok
  end

  it "re-enables an expired disable on the tick" do
    monitor.update!(enabled: false, disabled_reason: "x", disabled_until: 1.minute.from_now)

    travel_to(2.minutes.from_now) { described_class.perform_now }

    expect(monitor.reload.read_attribute(:enabled)).to be(true)
  end

  it "enforces retention at most once an hour" do
    expect { described_class.perform_now }.to have_enqueued_job(Monitors::PurgeRetentionJob).once

    expect { described_class.perform_now }.not_to have_enqueued_job(Monitors::PurgeRetentionJob)

    travel_to(61.minutes.from_now) do
      expect { described_class.perform_now }.to have_enqueued_job(Monitors::PurgeRetentionJob).once
    end
  end

  it "runs on the control plane queue, and the purge on the cleanup queue" do
    expect(described_class.new.queue_name).to eq("control_plane")
    expect(Monitors::PurgeRetentionJob.new.queue_name).to eq("cleanup")
  end

  describe "the plugin tick" do
    it "is declared once a minute and enqueues the scheduler job" do
      manifest = Syrus::PluginRegistry.registered_manifest("monitors")

      expect(manifest.tick_interval).to eq(1.minute)
      expect { Monitors::Callbacks.on_tick }.to have_enqueued_job(described_class)
    end
  end

  describe "worker boot" do
    it "interrupts runs owned by the restarted worker" do
      run = create_run(monitor, state: "running", worker_hostname: "worker-1")
      allow(SyrusVersion).to receive_messages(role: "worker", hostname: "worker-1")

      Monitors::Callbacks.on_boot

      expect(run.reload).to be_interrupted
    end

    it "does not claim a worker restart when another process role boots" do
      run = create_run(monitor, state: "running", worker_hostname: "worker-1")
      allow(SyrusVersion).to receive_messages(role: "web", hostname: "worker-1")

      Monitors::Callbacks.on_boot

      expect(run.reload).to be_running
    end
  end
end

RSpec.describe Monitors::PurgeRetentionJob, :monitors do
  it "purges what the instance's retention settings no longer keep" do
    monitor = create_monitor_with_version
    run = create_run(monitor, state: "passed")
    result = run.step_results.create!(step_id: "health", position: 0, outcome: "passed", fields: {}, duration_ms: 1)
    result.update_columns(created_at: 100.days.ago)

    described_class.perform_now

    expect(Monitors::StepResult.exists?(result.id)).to be(false)
    expect(Monitors::Run.exists?(run.id)).to be(true)
  end
end
