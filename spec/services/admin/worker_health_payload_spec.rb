require "rails_helper"

RSpec.describe Admin::WorkerHealthPayload do
  def instance(hostname:, observed_at: Time.current)
    InstanceVersion.create!(
      hostname: hostname,
      role: "worker",
      version: "abc123",
      started_at: observed_at - 5.minutes,
      last_heartbeat_at: observed_at
    )
  end

  def sample(hostname:, worker_storage_key:, observed_at:, cpu:)
    WorkerHostHealthSample.create!(
      hostname: hostname,
      worker_storage_key: worker_storage_key,
      role: "worker",
      version: "abc123",
      observed_at: observed_at,
      cpu_used_percent: cpu,
      memory_used_percent: 40.0,
      data_root_used_percent: 30.0
    )
  end

  describe "time range validation" do
    it "rejects equal and reversed endpoints before querying samples" do
      queries = []
      track = lambda do |*, payload|
        queries << payload[:sql] if payload[:name] != "SCHEMA" && payload[:sql].include?(WorkerHostHealthSample.table_name)
      end
      ActiveSupport::Notifications.subscribed(track, "sql.active_record") do
        expect {
          described_class.new(since: "2026-11-01T01:30:00-04:00", until_time: "2026-11-01T01:30:00-04:00").as_json
        }.to raise_error(ArgumentError)

        expect {
          described_class.new(since: "2026-11-01T01:30:00-05:00", until_time: "2026-11-01T01:45:00-04:00").as_json
        }.to raise_error(ArgumentError)
      end
      expect(queries).to be_empty
    end

    it "rejects malformed caller-provided endpoints instead of defaulting them" do
      expect { described_class.new(since: "yesterday-ish") }
        .to raise_error(ArgumentError)
      expect { described_class.new(until_time: "not-a-time") }
        .to raise_error(ArgumentError)
    end

    it "accepts narrow ranges across offsets and preserves maximum caps" do
      payload = described_class.new(
        hostname: "missing-worker",
        since: "2026-03-08T01:59:59-05:00",
        until_time: "2026-03-08T03:00:00-04:00",
        sample_limit_per_host: 101,
        minute_bucket_window_minutes: 1441
      ).as_json

      expect(payload.fetch(:hosts)).to eq([])
      expect(payload.fetch(:range)).to eq(
        since: "2026-03-08T01:59:59-05:00",
        until: "2026-03-08T03:00:00-04:00"
      )
      expect(payload.dig(:minute_bucket, :window_minutes)).to eq(1440)
    end
  end

  it "groups restarted pod hostnames into one durable worker history row" do
    now = Time.zone.parse("2026-09-18 16:00:00 UTC")
    travel_to(now) do
      instance(hostname: "syrus-worker-new", observed_at: now)
      sample(hostname: "syrus-worker-old", worker_storage_key: "storage-a", observed_at: now - 20.minutes, cpu: 20.0)
      sample(hostname: "syrus-worker-new", worker_storage_key: "storage-a", observed_at: now - 1.minute, cpu: 65.0)

      payload = described_class.new(since: (now - 1.hour).iso8601, until_time: now.iso8601).as_json

      expect(payload.fetch(:current).pluck(:hostname, :worker_storage_key)).to eq([
        [ "syrus-worker-new", "storage-a" ]
      ])

      host = payload.fetch(:hosts).sole
      expect(host).to include(
        key: "storage-a",
        worker_storage_key: "storage-a",
        hostname: "syrus-worker-new",
        status: "current"
      )
      expect(host.fetch(:recent_samples).pluck(:hostname)).to eq([ "syrus-worker-new", "syrus-worker-old" ])
      expect(host.dig(:windows, "1h", :sample_count)).to eq(2)
    end
  end

  it "includes capabilities for current workers and recent samples" do
    now = Time.zone.parse("2026-09-18 16:00:00 UTC")
    travel_to(now) do
      InstanceVersion.create!(
        hostname: "syrus-worker-a",
        role: "worker",
        version: "abc123",
        started_at: now - 5.minutes,
        last_heartbeat_at: now,
        capabilities: { "os" => [ "macos" ] },
        capability_diagnostics: { "xcode" => true }
      )
      WorkerHostHealthSample.create!(
        hostname: "syrus-worker-a",
        worker_storage_key: "storage-a",
        role: "worker",
        version: "abc123",
        observed_at: now - 1.minute,
        cpu_used_percent: 20,
        capabilities: { "os" => [ "macos" ] },
        capability_diagnostics: { "xcode" => true }
      )

      payload = described_class.new(since: (now - 1.hour).iso8601, until_time: now.iso8601).as_json

      expect(payload.dig(:current, 0, :capabilities)).to include("os" => [ "macos" ])
      expect(payload.dig(:current, 0, :capability_diagnostics)).to include("xcode" => true)
      expect(payload.dig(:hosts, 0, :recent_samples, 0, :capabilities)).to include("os" => [ "macos" ])
    end
  end

  it "includes macOS updater state for current workers and recent samples" do
    now = Time.zone.parse("2026-10-03 16:00:00 UTC")
    travel_to(now) do
      InstanceVersion.create!(
        hostname: "mac-mini-a",
        role: "worker",
        version: "oldsha",
        started_at: now - 5.minutes,
        last_heartbeat_at: now,
        desired_version: { "version" => "1.2.3", "git_sha" => "newsha" },
        macos_updater_status: { "state" => "failed", "message" => "checksum mismatch", "observed_at" => now.iso8601 }
      )
      WorkerHostHealthSample.create!(
        hostname: "mac-mini-a",
        worker_storage_key: "storage-a",
        role: "worker",
        version: "oldsha",
        observed_at: now - 1.minute,
        cpu_used_percent: 20,
        desired_version: { "version" => "1.2.3", "git_sha" => "newsha" },
        macos_updater_status: { "state" => "failed", "message" => "checksum mismatch", "observed_at" => now.iso8601 }
      )

      payload = described_class.new(since: (now - 1.hour).iso8601, until_time: now.iso8601).as_json

      expect(payload.dig(:current, 0, :macos_updater_state)).to eq("failed")
      expect(payload.dig(:current, 0, :desired_version)).to include("git_sha" => "newsha")
      expect(payload.dig(:current, 0, :macos_updater_status)).to include("message" => "checksum mismatch")
      expect(payload.dig(:hosts, 0, :recent_samples, 0, :macos_updater_state)).to eq("failed")
    end
  end

  it "falls back to hostname for legacy rows without a worker storage key" do
    now = Time.zone.parse("2026-09-18 16:00:00 UTC")
    travel_to(now) do
      sample(hostname: "legacy-worker", worker_storage_key: nil, observed_at: now - 1.minute, cpu: 35.0)

      host = described_class.new(since: (now - 1.hour).iso8601, until_time: now.iso8601).as_json.fetch(:hosts).sole

      expect(host).to include(key: "legacy-worker", worker_storage_key: "legacy-worker", hostname: "legacy-worker")
    end
  end

  describe "environment smoke failures" do
    def report(checks)
      {
        "environment_smoke" => {
          "status" => "degraded", "failed" => checks.keys,
          "checks" => checks.transform_values { |attrs| { "status" => "failed" }.merge(attrs) }
        }
      }
    end

    def current_health(diagnostics)
      now = Time.zone.parse("2026-09-18 16:00:00 UTC")
      travel_to(now) do
        InstanceVersion.create!(hostname: "mac-mini-a", role: "worker", version: "abc123", started_at: now - 5.minutes,
          last_heartbeat_at: now, capability_diagnostics: diagnostics)
        sample(hostname: "mac-mini-a", worker_storage_key: "storage-a", observed_at: now - 1.minute, cpu: 20.0)
        described_class.new(since: (now - 1.hour).iso8601, until_time: now.iso8601).as_json.dig(:current, 0, :health)
      end
    end

    it "warns with the reason when a check that keeps the worker off some work failed" do
      health = current_health(report("mysql_client" => { "reason" => "no mysql_config found", "essential" => false }))

      expect(health).to include(level: "warning")
      expect(health.fetch(:reasons)).to include("environment check mysql_client failed: no mysql_config found")
    end

    it "is critical when a check every Run needs failed" do
      health = current_health(report("workflow_data_root" => { "reason" => "flock failed", "essential" => true }))

      expect(health).to include(level: "critical")
    end

    it "does not raise the level for an advisory check" do
      health = current_health(report("gh" => { "reason" => "`gh` is not on PATH", "advisory" => true }))

      expect(health.fetch(:reasons).grep(/environment check/)).to be_empty
    end
  end
end
