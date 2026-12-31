require "rails_helper"

RSpec.describe BuildCache::XcodeCompilerCas::MaintenanceJob do
  include ActiveJob::TestHelper

  def worker(hostname, os: "macos", heartbeat: Time.current)
    Syrus::Host::InstanceVersion.create!(hostname:, role: "worker", version: "abc", started_at: 2.hours.ago,
      last_heartbeat_at: heartbeat, capabilities: { "os" => [ os ] })
  end

  def queue_processes(queues_by_host)
    processes = queues_by_host.map do |hostname, queues|
      Struct.new(:hostname, :last_heartbeat_at, :metadata).new(hostname, Time.current, { "queues" => queues })
    end
    # Verifying a stub on the real model loads its schema, but other specs can drop the queue tables.
    stub_const("SolidQueue::Process", double("Solid Queue process model"))
    allow(SolidQueue::Process).to receive(:where).with(no_args).and_return(double(not: processes))
  end

  def dispatched_queues
    enqueued_jobs.select { |job| job[:job] == described_class }.pluck(:queue)
  end

  it "dispatches a clear once per live Mac storage root, including shared roots" do
    worker("mac-a")
    worker("mac-b")
    queue_processes(
      "mac-a" => %w[resume-storage-a resume-shared cleanup],
      "mac-b" => %w[resume-storage-b resume-shared]
    )

    described_class.perform_now("fan_out_clear", "cache corruption", 7, 11)

    roots = %w[resume-storage-a resume-storage-b resume-shared]
    expect(dispatched_queues).to match_array(roots)
    roots.each do |queue|
      expect(described_class).to have_been_enqueued.on_queue(queue).with("clear", "cache corruption", 7, 11)
    end
  end

  it "does not clear the coordinator's local disk when no Mac storage root is live" do
    queue_processes({})
    allow(RbConfig::CONFIG).to receive(:fetch).and_call_original
    allow(RbConfig::CONFIG).to receive(:fetch).with("host_os", any_args).and_return("linux")

    Dir.mktmpdir do |dir|
      root = Pathname(dir).join("cache", "xcode")
      namespace = root.join("trust", "toolchain", "generation")
      namespace.mkpath
      previous_root = ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"]
      ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"] = root.to_s

      expect(described_class.perform_now("fan_out_clear", "cache corruption", 7, 11)).to include("dispatched_roots" => 0)
      expect(dispatched_queues).to be_empty
      expect(namespace).to exist
    ensure
      ENV["SYRUS_XCODE_COMPILATION_CACHE_ROOT"] = previous_root
    end
  end

  it "selects only fresh workers advertising macOS" do
    worker("xcode-mac")
    worker("linux-worker", os: "linux")
    worker("stale-mac", heartbeat: 1.hour.ago)
    queue_processes("xcode-mac" => "resume-mac", "linux-worker" => "resume-linux", "stale-mac" => "resume-stale")

    described_class.perform_now("fan_out_clear", "cache corruption", 7, 11)

    expect(dispatched_queues).to contain_exactly("resume-mac")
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
