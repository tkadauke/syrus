require "rails_helper"

RSpec.describe BuildCache::XcodeCompilerCas::MaintenanceJob do
  it "fans a reason-required clear out to every live storage root" do
    now = Time.current
    processes = [
      double(last_heartbeat_at: now, metadata: { "queues" => [ "runs", "resume-storage-a" ] }),
      double(last_heartbeat_at: now, metadata: { "queues" => [ "resume-storage-b" ] })
    ]
    relation = double
    allow(SolidQueue::Process).to receive(:where).and_return(relation)
    allow(relation).to receive(:not).and_return(processes)

    expect {
      described_class.perform_now("fan_out_clear", "cache corruption", 7, 11)
    }.to have_enqueued_job(described_class).exactly(2).times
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
