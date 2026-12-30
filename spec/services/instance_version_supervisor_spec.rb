require "rails_helper"

RSpec.describe InstanceVersionSupervisor do
  let(:capability_snapshot) do
    {
      capabilities: { "os" => [ "linux" ] },
      diagnostics: { "configured" => false }
    }
  end

  before do
    allow(WorkerCapabilities).to receive(:current).and_return(capability_snapshot)
  end

  it "reports the active plugin versions and local load states in the existing heartbeat payload" do
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register(default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, name: "weather", version: "1.2.3", provides: {})
    sp = InstanceVersion.create!(hostname: "syrus-web-plugins", role: "web", version: "abc",
      started_at: 2.minutes.ago, last_heartbeat_at: 75.seconds.ago)

    described_class.heartbeat(sp)

    expect(sp.reload.plugin_set_details.fetch("plugins").sole).to include(
      "name" => "weather", "version" => "1.2.3", "state" => "ok"
    )
  ensure
    Syrus::PluginRegistry.reset!
  end

  describe ".heartbeat" do
    around { |example| freeze_time { example.run } }

    it "bumps last_heartbeat_at on the supplied instance" do
      sp = InstanceVersion.create!(hostname: "syrus-web-abc", role: "web", version: "abc",
                                    started_at: 2.minutes.ago, last_heartbeat_at: 75.seconds.ago)

      described_class.heartbeat(sp)

      expect(sp.reload.last_heartbeat_at).to eq(Time.current)
    end

    it "stamps the worker's data-root usage on each heartbeat (worker role only)" do
      allow(SyrusVersion).to receive(:role).and_return("worker")
      snapshot = DataRootDiskUsage::Snapshot.new(
        path: "/syrus-home/.syrus", filesystem: "/dev/x", total_bytes: 100.gigabytes,
        used_bytes: 94.gigabytes, available_bytes: 6.gigabytes, used_percent: 94,
        mounted_on: "/syrus-home", observed_at: Time.current
      )
      allow(DataRootDiskUsage).to receive(:read).and_return(snapshot)
      sp = InstanceVersion.create!(hostname: "syrus-worker-1", role: "worker", version: "abc",
                                    started_at: 2.minutes.ago, last_heartbeat_at: 75.seconds.ago)

      described_class.heartbeat(sp)

      sp.reload
      expect(sp.data_root_used_percent).to eq(94)
      expect(sp.data_root_available_bytes).to eq(6.gigabytes)
      expect(sp.data_root_alert_level).to eq(:warning)
      expect(sp.capabilities).to eq("os" => [ "linux" ])
      expect(sp.capability_diagnostics).to eq("configured" => false)
      sample = WorkerHostHealthSample.find_by!(hostname: sp.hostname, observed_at: sp.last_heartbeat_at)
      expect(sample).to have_attributes(
        data_root_used_percent: snapshot.used_percent, data_root_available_bytes: snapshot.available_bytes,
        capabilities: sp.capabilities, capability_diagnostics: sp.capability_diagnostics
      )
    end

    # A worker whose toolchain was repaired takes work again without a restart.
    it "refreshes a worker's environment smoke report before publishing its capabilities" do
      allow(WorkerEnvironmentSmoke).to receive(:publishable?).and_return(true)
      available = false
      allow(WorkerEnvironmentSmoke).to receive(:refresh_if_stale!) { available = true }
      allow(WorkerCapabilities).to receive(:current) do
        capability_snapshot.merge(diagnostics: { "configured" => available })
      end
      sp = InstanceVersion.create!(hostname: "syrus-worker-smoke", role: "worker", version: "abc",
                                    started_at: 2.minutes.ago, last_heartbeat_at: 75.seconds.ago)

      described_class.heartbeat(sp)

      expect(sp.reload.capability_diagnostics).to include("configured" => true)
    end

    it "keeps heartbeating when the environment smoke refresh raises" do
      allow(WorkerEnvironmentSmoke).to receive(:publishable?).and_return(true)
      allow(WorkerEnvironmentSmoke).to receive(:refresh_if_stale!).and_raise(Errno::EIO)
      sp = InstanceVersion.create!(hostname: "syrus-worker-smoke", role: "worker", version: "abc",
                                    started_at: 2.minutes.ago, last_heartbeat_at: 75.seconds.ago)

      described_class.heartbeat(sp)

      expect(sp.reload.last_heartbeat_at).to eq(Time.current)
    end

    it "does not measure disk on a web pod" do
      allow(SyrusVersion).to receive(:role).and_return("web")
      expect(DataRootDiskUsage).not_to receive(:read)
      sp = InstanceVersion.create!(hostname: "syrus-web-1", role: "web", version: "abc",
                                    started_at: 1.minute.ago, last_heartbeat_at: 30.seconds.ago)

      described_class.heartbeat(sp)

      expect(sp.reload.data_root_used_percent).to be_nil
      expect(WorkerHostHealthSample.where(hostname: sp.hostname)).to be_empty
    end

    it "is a no-op when the row has already been finalized" do
      sp = InstanceVersion.create!(hostname: "syrus-web-abc", role: "web", version: "abc",
                                    started_at: 1.minute.ago, last_heartbeat_at: 30.seconds.ago,
                                    finished_at: 5.seconds.ago, outcome: "shutdown")
      before_heartbeat = sp.last_heartbeat_at

      described_class.heartbeat(sp)

      expect(sp.reload.last_heartbeat_at).to eq(before_heartbeat)
      expect(WorkerHostHealthSample.where(hostname: sp.hostname)).to be_empty
    end

    it "skips a redundant write when another process already refreshed the heartbeat" do
      sp = InstanceVersion.create!(hostname: "syrus-web-abc", role: "web", version: "abc",
                                    started_at: 1.minute.ago, last_heartbeat_at: 5.seconds.ago)
      before_heartbeat = sp.last_heartbeat_at

      described_class.heartbeat(sp, now: Time.current)

      expect(sp.reload.last_heartbeat_at).to eq(before_heartbeat)
      expect(WorkerHostHealthSample.where(hostname: sp.hostname)).to be_empty
    end

    it "still writes when the heartbeat is stale enough to refresh" do
      sp = InstanceVersion.create!(hostname: "syrus-web-abc", role: "web", version: "abc",
                                    started_at: 2.minutes.ago, last_heartbeat_at: 75.seconds.ago)

      described_class.heartbeat(sp)

      expect(sp.reload.last_heartbeat_at).to eq(Time.current)
    end

    it "keeps the heartbeat alive when historical sampling fails" do
      allow(SyrusVersion).to receive(:role).and_return("worker")
      allow(DataRootDiskUsage).to receive(:read).and_return(nil)
      allow(WorkerHostHealthSampler).to receive(:record!).and_raise(StandardError, "sample failed")
      sp = InstanceVersion.create!(hostname: "syrus-worker-2", role: "worker", version: "abc",
                                    started_at: 2.minutes.ago, last_heartbeat_at: 75.seconds.ago)

      expect { described_class.heartbeat(sp) }.not_to raise_error
      expect(sp.reload.last_heartbeat_at).to eq(Time.current)
    end
  end

  describe ".finalize" do
    it "stamps finished_at and outcome on a running row" do
      sp = InstanceVersion.create!(hostname: "syrus-web-abc", role: "web", version: "abc",
                                    started_at: 1.minute.ago, last_heartbeat_at: 5.seconds.ago)

      described_class.finalize(sp, outcome: "shutdown")

      sp.reload
      expect(sp).to be_finished
      expect(sp.outcome).to eq("shutdown")
    end

    it "is idempotent — calling twice doesn't move finished_at" do
      sp = InstanceVersion.create!(hostname: "syrus-web-abc", role: "web", version: "abc",
                                    started_at: 1.minute.ago, last_heartbeat_at: 5.seconds.ago)
      described_class.finalize(sp, outcome: "shutdown")
      first_finished_at = sp.reload.finished_at

      described_class.finalize(sp, outcome: "shutdown")

      expect(sp.reload.finished_at).to eq(first_finished_at)
    end
  end

  describe ".ensure_running" do
    after { described_class.reset_for_tests! }

    it "is a no-op in the test environment" do
      expect { described_class.ensure_running }.not_to raise_error
      expect(InstanceVersion.count).to eq(0)
    end

    it "does not fail boot when instance registration hits a lock timeout" do
      thread = instance_double(Thread, alive?: true, kill: nil)
      allow(described_class).to receive(:disabled?).and_return(false)
      allow(described_class).to receive(:register_instance!).and_raise(ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded")
      allow(described_class).to receive(:spawn_heartbeat_thread).and_return(thread)
      allow(described_class).to receive(:install_at_exit_hook).and_return(true)

      expect { described_class.ensure_running }.not_to raise_error
      expect(InstanceVersion.count).to eq(0)
    end
  end
end
