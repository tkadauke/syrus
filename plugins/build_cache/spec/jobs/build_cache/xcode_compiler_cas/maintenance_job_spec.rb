require "rails_helper"

RSpec.describe BuildCache::XcodeCompilerCas::MaintenanceJob do
  include ActiveJob::TestHelper

  it "fans a reason-required clear out to every live Mac storage root" do
    now = Time.current
    processes = [
      double(hostname: "mac-a", last_heartbeat_at: now, metadata: { "queues" => [ "runs", "resume-storage-a" ] }),
      double(hostname: "mac-b", last_heartbeat_at: now, metadata: { "queues" => [ "resume-storage-b" ] }),
      double(hostname: "linux-a", last_heartbeat_at: now, metadata: { "queues" => [ "resume-linux" ] })
    ]
    relation = double
    process_model = class_double("SolidQueue::Process")
    stub_const("SolidQueue::Process", process_model)
    allow(process_model).to receive(:where).and_return(relation)
    allow(relation).to receive(:not).and_return(processes)
    allow_any_instance_of(described_class).to receive(:mac_worker_hostnames).and_return(Set["mac-a", "mac-b"])

    expect {
      described_class.perform_now("fan_out_clear", "cache corruption", 7, 11)
    }.to have_enqueued_job(described_class).exactly(2).times
    expect(enqueued_jobs.map { |job| job[:queue] }).to contain_exactly("resume-storage-a", "resume-storage-b")
  end

  it "does not clear the coordinator's local disk when no Mac storage root is live" do
    allow_any_instance_of(described_class).to receive(:live_resume_queues).and_return([])
    allow_any_instance_of(described_class).to receive(:macos_host?).and_return(false)

    expect(described_class.perform_now("fan_out_clear", "cache corruption", 7, 11)).to eq("dispatched_roots" => 0)
  end

  it "selects only fresh workers advertising macOS" do
    now = Time.current
    Syrus::Host::InstanceVersion.create!(hostname: "xcode-mac", role: "worker", version: "abc", started_at: 1.hour.ago,
      last_heartbeat_at: now, capabilities: { "os" => [ "macos" ] })
    Syrus::Host::InstanceVersion.create!(hostname: "linux-worker", role: "worker", version: "abc", started_at: 1.hour.ago,
      last_heartbeat_at: now, capabilities: { "os" => [ "linux" ] })
    Syrus::Host::InstanceVersion.create!(hostname: "stale-mac", role: "worker", version: "abc", started_at: 2.hours.ago,
      last_heartbeat_at: 1.hour.ago, capabilities: { "os" => [ "macos" ] })

    expect(described_class.new.send(:mac_worker_hostnames)).to eq(Set["xcode-mac"])
  end

  it "clears the local root without touching active namespaces" do
    Dir.mktmpdir do |dir|
      root = Pathname(dir).join("cache", "xcode")
      inactive = root.join("trust-a", "toolchain-a", "generation-a")
      active = root.join("trust-a", "toolchain-b", "generation-b")
      inactive.mkpath
      active.mkpath
      active.join(".syrus-active-1").write("")
      previous_root = ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"]
      ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"] = root.to_s
      result = described_class.perform_now("clear", "cache corruption", 7, 11)

      expect(result.fetch("removed_namespaces")).to eq(1)
      expect(inactive).not_to exist
      expect(active).to exist
    ensure
      previous_root.nil? ? ENV.delete("SYRUS_XCODE_COMPILATION_CACHE_ROOT") : ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"] = previous_root
    end
  end
end
