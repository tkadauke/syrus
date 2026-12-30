require "rails_helper"

RSpec.describe WorkerHostHealthSampler do
  before { allow(File).to receive(:read).and_call_original }

  def stub_host_files(&read)
    allow(File).to receive(:read).with(%r{\A/(proc|sys)/}, any_args) do |path, *|
      read.call(path)
    end
  end

  describe ".parse_meminfo" do
    it "extracts total, available, and used percentage" do
      metrics = described_class.parse_meminfo(<<~MEMINFO)
        MemTotal:       1000000 kB
        MemFree:         200000 kB
        MemAvailable:    250000 kB
      MEMINFO

      expect(metrics).to eq(
        total_bytes: 1_000_000.kilobytes,
        available_bytes: 250_000.kilobytes,
        used_percent: 75.0
      )
    end

    it "falls back to MemFree when MemAvailable is absent" do
      metrics = described_class.parse_meminfo(<<~MEMINFO)
        MemTotal:       1000000 kB
        MemFree:         200000 kB
      MEMINFO

      expect(metrics[:available_bytes]).to eq(200_000.kilobytes)
      expect(metrics[:used_percent]).to eq(80.0)
    end
  end

  describe ".sample memory readings" do
    def sampled_memory
      sample = described_class.sample
      {
        total_bytes: sample.fetch(:memory_total_bytes),
        available_bytes: sample.fetch(:memory_available_bytes),
        used_percent: sample.fetch(:memory_used_percent)
      }
    end

    let(:node_meminfo) do
      <<~MEMINFO
        MemTotal:       41068372 kB
        MemFree:        10000000 kB
        MemAvailable:   15600000 kB
      MEMINFO
    end

    before do
      allow(File).to receive(:read).with("/proc/meminfo").and_return(node_meminfo)
    end

    # Regression: a 16 GiB worker pod on a ~40 GiB node read ~62% from
    # /proc/meminfo while its own cgroup was at the limit, so the memory
    # health dimension never warned before the container was OOM-killed.
    it "reports against the container's cgroup limit when it is below the node's memory" do
      allow(RunProcessParallelism).to receive_messages(
        effective_memory_limit_bytes: 16.gigabytes,
        current_memory_bytes: 15.gigabytes
      )

      metrics = sampled_memory

      expect(metrics).to eq(
        total_bytes: 16.gigabytes,
        available_bytes: 1.gigabyte,
        used_percent: 93.75
      )
      expect(WorkerHealthSampleAnalysis.health_for(
        WorkerHostHealthSample.new(memory_used_percent: metrics[:used_percent], observed_at: Time.current)
      )[:level]).not_to eq("ok")
    end

    it "clamps a working set above the limit to fully used" do
      allow(RunProcessParallelism).to receive_messages(
        effective_memory_limit_bytes: 16.gigabytes,
        current_memory_bytes: 17.gigabytes
      )

      expect(sampled_memory).to include(available_bytes: 0, used_percent: 100.0)
    end

    it "keeps the node figures when no cgroup limit binds below them" do
      allow(RunProcessParallelism).to receive_messages(
        effective_memory_limit_bytes: 41_068_372.kilobytes,
        current_memory_bytes: 2.gigabytes
      )

      expect(sampled_memory).to eq(described_class.parse_meminfo(node_meminfo))
    end

    it "keeps the node figures when the cgroup working set is unreadable" do
      allow(RunProcessParallelism).to receive_messages(
        effective_memory_limit_bytes: 16.gigabytes,
        current_memory_bytes: nil
      )

      expect(sampled_memory).to eq(described_class.parse_meminfo(node_meminfo))
    end
  end

  describe ".parse_pressure" do
    it "extracts avg10 pressure values for some and full" do
      metrics = described_class.parse_pressure(<<~PRESSURE)
        some avg10=1.23 avg60=0.50 avg300=0.10 total=12345
        full avg10=0.07 avg60=0.03 avg300=0.01 total=456
      PRESSURE

      expect(metrics).to eq(some: 1.23, full: 0.07)
    end
  end

  describe ".parse_cpu_stat" do
    it "extracts aggregate idle and total jiffies" do
      snapshot = described_class.parse_cpu_stat("cpu  100 20 30 400 50 0 0 0 0 0\n")

      expect(snapshot.idle).to eq(450)
      expect(snapshot.total).to eq(600)
    end
  end

  describe ".sample" do
    before do
      allow(DataRootDiskUsage).to receive(:read).and_return(nil)
      allow(described_class).to receive(:cpu_used_percent).and_return(1.0)
      allow(described_class).to receive(:load_average).and_return([ 1.73, 1.2, 1.0 ])
      allow(described_class).to receive(:memory_metrics).and_return({})
    end

    it "returns partial metrics when host files are unavailable" do
      stub_host_files { raise Errno::ENOENT }
      allow(described_class).to receive(:cpu_used_percent).and_call_original
      allow(described_class).to receive(:load_average).and_call_original
      allow(described_class).to receive(:memory_metrics).and_call_original

      metrics = described_class.sample(observed_at: Time.zone.parse("2026-07-31 12:00:00 UTC"))

      expect(metrics).to include(
        cpu_used_percent: nil,
        load_1m: nil,
        memory_used_percent: nil,
        data_root_used_percent: nil,
        cpu_pressure_some: nil,
        io_pressure_full: nil
      )
      expect(metrics[:raw_metrics]).to include(
        sampler: "worker_host_health_sampler",
        observed_at: "2026-07-31T12:00:00Z",
        prepared_layer_cache_budget_bytes: 10.gigabytes,
        prepared_layer_cache_budget_source: "app_setting"
      )
    end

    it "reports the worker's prepared-cache environment override" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_PREPARED_LAYER_CACHE_GB").and_return("4")

      metrics = described_class.sample(observed_at: Time.zone.parse("2026-07-31 12:00:00 UTC"))

      expect(metrics[:raw_metrics]).to include(
        prepared_layer_cache_budget_bytes: 4.gigabytes,
        prepared_layer_cache_budget_source: "worker_environment"
      )
    end

    it "prefers cgroup v2 pressure files and records their source" do
      stub_host_files do |path|
        case path
        when "/proc/self/cgroup"
          "0::/kubepods.slice/pod-a/container-a\n"
        when "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/cpu.pressure"
          "some avg10=2.50 avg60=1.0 avg300=0.1 total=123\nfull avg10=0.20 avg60=0.1 avg300=0.0 total=4\n"
        when "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/io.pressure"
          "some avg10=0.75 avg60=0.2 avg300=0.1 total=456\nfull avg10=0.00 avg60=0.0 avg300=0.0 total=0\n"
        else
          raise Errno::ENOENT
        end
      end

      metrics = described_class.sample(observed_at: Time.zone.parse("2026-07-31 12:00:00 UTC"))

      expect(metrics).to include(
        cpu_pressure_some: 2.5,
        cpu_pressure_full: 0.2,
        io_pressure_some: 0.75,
        io_pressure_full: 0.0
      )
      expect(metrics[:raw_metrics]).to include(
        cpu_pressure_source: "cgroup",
        cpu_pressure_path: "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/cpu.pressure",
        io_pressure_source: "cgroup",
        io_pressure_path: "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/io.pressure"
      )
    end

    # Usage admission refuses on memory PSI, so the samples must show it: a
    # worker died at 89% host memory with no record of whether PSI had moved.
    it "records memory pressure with the sample" do
      stub_host_files do |path|
        case path
        when "/proc/self/cgroup"
          "0::/kubepods.slice/pod-a/container-a\n"
        when "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/memory.pressure"
          "some avg10=12.50 avg60=4.0 avg300=1.0 total=9\nfull avg10=3.00 avg60=1.0 avg300=0.2 total=2\n"
        else
          raise Errno::ENOENT
        end
      end

      metrics = described_class.sample(observed_at: Time.zone.parse("2026-07-31 12:00:00 UTC"))

      expect(metrics[:raw_metrics]).to include(
        memory_pressure_some: 12.5,
        memory_pressure_full: 3.0,
        memory_pressure_source: "cgroup",
        memory_pressure_path: "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/memory.pressure"
      )
    end

    it "falls back to proc pressure files when cgroup pressure files are absent" do
      stub_host_files do |path|
        case path
        when "/proc/self/cgroup"
          "0::/kubepods.slice/pod-a/container-a\n"
        when "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/cpu.pressure",
             "/sys/fs/cgroup/kubepods.slice/pod-a/container-a/io.pressure"
          raise Errno::ENOENT
        when "/proc/pressure/cpu"
          "some avg10=10.00 avg60=1.0 avg300=0.1 total=123\nfull avg10=1.00 avg60=0.1 avg300=0.0 total=4\n"
        when "/proc/pressure/io"
          "some avg10=3.50 avg60=0.2 avg300=0.1 total=456\nfull avg10=0.25 avg60=0.0 avg300=0.0 total=0\n"
        else
          raise Errno::ENOENT
        end
      end

      metrics = described_class.sample(observed_at: Time.zone.parse("2026-07-31 12:00:00 UTC"))

      expect(metrics).to include(
        cpu_pressure_some: 10.0,
        cpu_pressure_full: 1.0,
        io_pressure_some: 3.5,
        io_pressure_full: 0.25
      )
      expect(metrics[:raw_metrics]).to include(
        cpu_pressure_source: "proc",
        cpu_pressure_path: "/proc/pressure/cpu",
        io_pressure_source: "proc",
        io_pressure_path: "/proc/pressure/io"
      )
    end

    it "uses low cgroup pressure instead of a contradictory high node pressure sample" do
      stub_host_files do |path|
        case path
        when "/proc/self/cgroup"
          "0::/\n"
        when "/sys/fs/cgroup/cpu.pressure"
          "some avg10=0.25 avg60=0.10 avg300=0.01 total=123\nfull avg10=0.00 avg60=0.0 avg300=0.0 total=0\n"
        when "/sys/fs/cgroup/io.pressure"
          "some avg10=0.10 avg60=0.02 avg300=0.01 total=456\nfull avg10=0.00 avg60=0.0 avg300=0.0 total=0\n"
        when "/proc/pressure/cpu"
          "some avg10=68.45 avg60=55.0 avg300=30.0 total=999\nfull avg10=0.00 avg60=0.0 avg300=0.0 total=0\n"
        when "/proc/pressure/io"
          "some avg10=30.00 avg60=10.0 avg300=5.0 total=999\nfull avg10=0.00 avg60=0.0 avg300=0.0 total=0\n"
        else
          raise Errno::ENOENT
        end
      end

      metrics = described_class.sample(observed_at: Time.zone.parse("2026-07-31 12:00:00 UTC"))

      expect(metrics).to include(
        cpu_used_percent: 1.0,
        load_1m: 1.73,
        cpu_pressure_some: 0.25,
        io_pressure_some: 0.1
      )
      expect(metrics[:raw_metrics]).to include(cpu_pressure_source: "cgroup", io_pressure_source: "cgroup")
    end

    it "uses the supplied data-root snapshot instead of reading df again" do
      snapshot = DataRootDiskUsage::Snapshot.new(
        path: "/data", filesystem: "/dev/pvc", total_bytes: 100.gigabytes,
        used_bytes: 60.gigabytes, available_bytes: 40.gigabytes, used_percent: 60,
        mounted_on: "/data", observed_at: Time.current
      )
      stub_host_files { raise Errno::ENOENT }
      allow(described_class).to receive(:cpu_used_percent).and_call_original
      allow(described_class).to receive(:load_average).and_call_original
      allow(described_class).to receive(:memory_metrics).and_call_original
      expect(DataRootDiskUsage).not_to receive(:read)

      metrics = described_class.sample(data_root_snapshot: snapshot)

      expect(metrics).to include(
        data_root_used_percent: 60,
        data_root_available_bytes: 40.gigabytes,
        data_root_total_bytes: 100.gigabytes
      )
      expect(metrics[:raw_metrics]).to include(data_root_path: "/data", data_root_filesystem: "/dev/pvc")
    end

    it "prefers this container's own cgroup pressure over the node-wide /proc figures" do
      # The shape observed in production: the node reports heavy CPU
      # pressure generated by a throttled co-tenant, while this worker's own
      # cgroup is idle. Reading /proc here starved runs on a healthy worker.
      stub_host_files { raise Errno::ENOENT }
      allow(File).to receive(:read).with("/sys/fs/cgroup/cpu.pressure").and_return(
        "some avg10=0.00 avg60=0.00 avg300=0.00 total=20133\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=20122\n"
      )
      allow(File).to receive(:read).with("/sys/fs/cgroup/io.pressure").and_return(
        "some avg10=1.50 avg60=1.00 avg300=0.50 total=2395\nfull avg10=0.25 avg60=0.10 avg300=0.05 total=2395\n"
      )
      allow(File).to receive(:read).with("/proc/pressure/cpu").and_return(
        "some avg10=66.30 avg60=65.00 avg300=65.52 total=150231229266\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
      )
      allow(DataRootDiskUsage).to receive(:read).and_return(nil)

      metrics = described_class.sample

      expect(metrics).to include(cpu_pressure_some: 0.0, io_pressure_some: 1.5)
      expect(metrics[:raw_metrics][:pressure_sources]).to eq(cpu: "cgroup", io: "cgroup")
    end

    it "falls back to /proc pressure when cgroup v2 PSI is unavailable" do
      stub_host_files { raise Errno::ENOENT }
      allow(File).to receive(:read).with("/proc/pressure/cpu").and_return(
        "some avg10=12.00 avg60=10.00 avg300=9.00 total=1\nfull avg10=2.00 avg60=1.00 avg300=1.00 total=1\n"
      )
      allow(DataRootDiskUsage).to receive(:read).and_return(nil)

      metrics = described_class.sample

      expect(metrics).to include(cpu_pressure_some: 12.0, cpu_pressure_full: 2.0)
      expect(metrics[:raw_metrics][:pressure_sources]).to include(cpu: "proc")
    end
  end

  describe ".io_pressure_snapshot" do
    it "returns IO pressure and data-root filesystem context" do
      stub_host_files do |path|
        case path
        when "/proc/self/cgroup"
          "0::/\n"
        when "/sys/fs/cgroup/io.pressure"
          <<~PRESSURE
            some avg10=1.23 avg60=0.50 avg300=0.10 total=12345
            full avg10=0.07 avg60=0.03 avg300=0.01 total=456
          PRESSURE
        else
          raise Errno::ENOENT
        end
      end
      snapshot = DataRootDiskUsage::Snapshot.new(
        path: "/data", filesystem: "/dev/pvc", total_bytes: 100.gigabytes,
        used_bytes: 60.gigabytes, available_bytes: 40.gigabytes, used_percent: 60,
        mounted_on: "/data", observed_at: Time.current
      )
      allow(DataRootDiskUsage).to receive(:read).and_return(snapshot)

      expect(described_class.io_pressure_snapshot).to eq(
        io_pressure_some: 1.23,
        io_pressure_full: 0.07,
        io_pressure_source: "cgroup",
        data_root_used_percent: 60,
        data_root_filesystem: "/dev/pvc",
        data_root_mounted_on: "/data"
      )
    end

    it "omits fields it could not read instead of raising" do
      stub_host_files { raise Errno::ENOENT }
      allow(DataRootDiskUsage).to receive(:read).and_return(nil)

      expect(described_class.io_pressure_snapshot).to eq({})
    end

    it "does not block on the CPU-delta sample .sample takes" do
      stub_host_files { raise Errno::ENOENT }
      allow(DataRootDiskUsage).to receive(:read).and_return(nil)
      expect(described_class).not_to receive(:sleep)

      described_class.io_pressure_snapshot
    end
  end

  describe ".record!" do
    it "persists one sample row for each worker host observation" do
      capability_snapshot = {
        capabilities: { "os" => [ "linux" ] },
        diagnostics: { "docker" => true }
      }
      allow(WorkerCapabilities).to receive(:current).and_return(capability_snapshot)
      allow(described_class).to receive(:sample).and_return(
        cpu_used_percent: 12.5,
        load_1m: 1.0,
        load_5m: 0.8,
        load_15m: 0.6,
        memory_used_percent: 70.0,
        memory_available_bytes: 3.gigabytes,
        memory_total_bytes: 10.gigabytes,
        data_root_used_percent: 40.0,
        data_root_available_bytes: 60.gigabytes,
        data_root_total_bytes: 100.gigabytes,
        cpu_pressure_some: 0.1,
        cpu_pressure_full: 0.0,
        io_pressure_some: 0.2,
        io_pressure_full: 0.0,
        raw_metrics: { "source" => "spec" }
      )
      observed_at = Time.zone.parse("2026-07-31 12:00:00 UTC")
      first = InstanceVersion.create!(hostname: "worker-a", role: "worker", version: "abc", started_at: observed_at, last_heartbeat_at: observed_at)
      second = InstanceVersion.create!(hostname: "worker-b", role: "worker", version: "abc", started_at: observed_at, last_heartbeat_at: observed_at)
      allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-a", "storage-b")

      described_class.record!(instance: first, observed_at: observed_at)
      described_class.record!(instance: second, observed_at: observed_at)

      expect(WorkerHostHealthSample.order(:hostname).pluck(:hostname, :worker_storage_key, :role, :observed_at)).to eq([
        [ "worker-a", "storage-a", "worker", observed_at ],
        [ "worker-b", "storage-b", "worker", observed_at ]
      ])
      expect(WorkerHostHealthSample.first.cpu_used_percent).to eq(12.5)
      expect(WorkerHostHealthSample.first.capabilities).to eq("os" => [ "linux" ])
      expect(WorkerHostHealthSample.first.capability_diagnostics).to eq("docker" => true)
    end

    it "publishes the memory host admission has booked on the worker beside the measured numbers" do
      allow(WorkerCapabilities).to receive(:current).and_return(capabilities: {}, diagnostics: {})
      allow(described_class).to receive(:sample).and_return(raw_metrics: { "source" => "spec" })
      allow(RunMemoryBooking).to receive(:snapshot).and_call_original
      allow(RunMemoryBooking).to receive(:snapshot).with(hostname: "worker-a", now: anything)
        .and_return("booked_bytes" => 4.gigabytes, "booking_count" => 1)
      observed_at = Time.current
      instance = InstanceVersion.create!(hostname: "worker-a", role: "worker", version: "abc", started_at: observed_at, last_heartbeat_at: observed_at)

      described_class.record!(instance: instance, observed_at: observed_at)

      expect(WorkerHostHealthSample.last.raw_metrics).to include(
        "source" => "spec",
        "memory_booking" => { "booked_bytes" => 4.gigabytes, "booking_count" => 1 }
      )
    end
  end
end
