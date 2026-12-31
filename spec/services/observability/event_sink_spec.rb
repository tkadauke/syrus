require "rails_helper"

RSpec.describe Observability::EventSink do
  include ActiveJob::TestHelper

  around do |example|
    Dir.mktmpdir("syrus-observability-spool") do |dir|
      previous = ENV["SYRUS_OBSERVABILITY_SPOOL_ROOT"]
      ENV["SYRUS_OBSERVABILITY_SPOOL_ROOT"] = dir
      described_class.clear!
      example.run
      described_class.clear!
    ensure
      ENV["SYRUS_OBSERVABILITY_SPOOL_ROOT"] = previous
    end
  end

  before do
    Feature.where(slug: "operational_log_indexing").delete_all
    Feature.create!(slug: "operational_log_indexing", category: "Operations", name: "Operational log indexing", enabled: true)
    Feature.clear_enabled_cache!("operational_log_indexing")
    Factories.repository(user: Factories.user, owner: "tkadauke", name: "syrus")
    clear_enqueued_jobs
    allow(SyrusVersion).to receive(:hostname).and_return("host-a")
  end

  after { clear_enqueued_jobs }

  it "buffers performance events and persists them on flush" do
    described_class.append(
      kind: :performance,
      event: {
        "event" => PerformanceLogging::SLOW_PHASE_EVENT,
        "occurred_at" => Time.zone.parse("2026-08-14T03:00:00Z").iso8601(6),
        "app_revision" => "sha-a",
        "phase" => "dashboard_payload",
        "duration_ms" => 1250.0
      }
    )

    expect(PerformanceLogEvent.count).to eq(0)
    expect(described_class.recent(kind: :performance, limit: 10).first).to include("phase" => "dashboard_payload")

    described_class.flush!(kinds: [ :performance ])

    expect(PerformanceLogEvent.count).to eq(1)
    expect(PerformanceLogEvent.first).to have_attributes(
      event_name: PerformanceLogging::SLOW_PHASE_EVENT,
      app_revision: "sha-a",
      phase: "dashboard_payload",
      duration_ms: 1250.0
    )
  end

  it "keeps distinct performance events recorded at the same instant" do
    occurred_at = Time.zone.parse("2026-08-14T03:00:00Z").iso8601(6)

    described_class.append(kind: :performance, event: {
      "event" => PerformanceLogging::SLOW_REQUEST_EVENT,
      "occurred_at" => occurred_at,
      "app_revision" => "old-sha",
      "path" => "/old"
    })
    described_class.append(kind: :performance, event: {
      "event" => PerformanceLogging::SLOW_REQUEST_EVENT,
      "occurred_at" => occurred_at,
      "app_revision" => "new-sha",
      "path" => "/new"
    })

    expect(described_class.recent(kind: :performance, limit: 10).map { |event| event["path"] })
      .to contain_exactly("/old", "/new")
  end

  it "uses small batches for performance log inserts" do
    stream = Observability::EventStream.fetch(:performance)

    expect(stream.batch_size).to eq(25)
  end

  it "selects a persistence strategy when registering a stream" do
    expect(Observability::EventStream.fetch(:performance).persistence)
      .to be_a(Observability::EventStream::Persistence::InsertAll)
    expect(Observability::EventStream.fetch(:operational).persistence)
      .to be_a(Observability::EventStream::Persistence::CreateEach)
  end

  it "rejects unknown persistence strategies" do
    expect {
      Observability::EventStream.register(:unsupported, model: "PerformanceLogEvent", persist: :unsupported)
    }.to raise_error(KeyError)
  end

  it "allows a larger in-memory window for performance diagnostics than generic operational events" do
    stub_const("Observability::EventSink::MEMORY_LIMIT", 2)
    stub_const("Observability::EventSink::PERFORMANCE_MEMORY_LIMIT", 4)

    5.times do |index|
      described_class.append(kind: :operational, event: {
        "event" => "operational.log",
        "occurred_at" => "2026-08-14T03:00:0#{index}Z",
        "message" => "operational #{index}"
      })
      described_class.append(kind: :performance, event: {
        "event" => PerformanceLogging::BROWSER_TRACE_EVENT,
        "occurred_at" => "2026-08-14T03:00:0#{index}Z",
        "name" => "dashboard.route",
        "trace_id" => "trace-#{index}"
      })
    end

    expect(described_class.recent(kind: :operational, limit: 10).size).to eq(2)
    expect(described_class.recent(kind: :performance, limit: 10).size).to eq(4)
  end

  it "spools operational events and persists them only when flushed" do
    described_class.append(
      kind: :operational,
      event: {
        "event" => "operational.log",
        "occurred_at" => Time.current.iso8601(6),
        "level" => "error",
        "role" => "worker",
        "hostname" => "host-a",
        "source" => "spec",
        "message" => "sidecar failed",
        "context" => { "run_id" => "81234" }
      },
      durable: true
    )

    expect(OperationalLogEvent.count).to eq(0)
    expect(Dir.glob(File.join(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT"), "**", "*.jsonl"))).not_to be_empty

    described_class.clear!(kind: :operational)
    expect(OperationalLogEvent.count).to eq(0)
  end

  it "clears what every kind has spooled, and a spool root nothing was spooled to" do
    spooled = -> { Dir.glob(File.join(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT"), "**", "*.jsonl")) }
    %i[operational workflow_activity].each do |kind|
      described_class.append(kind:, durable: true, event: { "occurred_at" => Time.current.iso8601(6), "source" => "spec" })
    end
    expect(spooled.call.map { |path| path.split("/")[-3] }).to contain_exactly("operational", "workflow_activity")

    described_class.clear!

    expect(spooled.call).to be_empty
    expect(described_class.recent(kind: :operational, limit: 10)).to be_empty
    # The around hook restores the variable afterwards.
    ENV["SYRUS_OBSERVABILITY_SPOOL_ROOT"] = File.join(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT"), "never-spooled")
    expect { described_class.clear! }.not_to raise_error
  end

  it "deduplicates memory and spool copies when flushing durable operational events" do
    event = {
      "occurred_at" => Time.current.iso8601(6),
      "level" => "warn",
      "role" => "worker",
      "hostname" => "host-a",
      "source" => "spec",
      "message" => "queued retry",
      "context" => {}
    }

    described_class.append(kind: :operational, event: event, durable: true)

    expect {
      described_class.flush!(kinds: [ :operational ])
    }.to change(OperationalLogEvent, :count).by(1)
    expect(enqueued_jobs.map { |job| job[:job] }).to include(IndexOperationalLogEventsJob)
  end

  it "does not duplicate durable events when two flushers race between memory and spool drains" do
    event = {
      "occurred_at" => Time.current.iso8601(6),
      "level" => "warn",
      "role" => "worker",
      "hostname" => "host-a",
      "source" => "spec",
      "message" => "racy durable event",
      "context" => {}
    }
    described_class.append(kind: :operational, event: event, durable: true)

    first_drain_started = Queue.new
    release_first_flush = Queue.new
    original_drain_memory = described_class.method(:drain_memory)
    calls = 0
    allow(described_class).to receive(:drain_memory) do |kind|
      result = original_drain_memory.call(kind)
      calls += 1
      if calls == 1
        first_drain_started << true
        release_first_flush.pop
      end
      result
    end

    first = Thread.new { described_class.flush!(kinds: [ :operational ]) }
    begin
      Timeout.timeout(60, Timeout::Error, "First flush never drained the buffer") { first_drain_started.pop }
      second = Thread.new { described_class.flush!(kinds: [ :operational ]) }
      Timeout.timeout(60, Timeout::Error, "Second flush never blocked or finished") do
        Thread.pass while second.alive? && second.status != "sleep"
      end
    ensure
      release_first_flush << true
      [ first, second ].compact.each(&:value)
    end

    expect(OperationalLogEvent.where(message: "racy durable event").count).to eq(1)
  end

  it "logs instead of silently dropping an event when append fails" do
    allow(described_class).to receive(:append_memory).and_raise(RuntimeError, "buffer mutex poisoned")
    allow(Rails.logger).to receive(:error)

    result = described_class.append(kind: :operational, event: { "message" => "hello" })

    expect(result).to be_nil
    expect(Rails.logger).to have_received(:error).with(a_string_matching(/append failed for operational.*RuntimeError.*buffer mutex poisoned/))
  end

  it "logs and restores events to the buffer instead of silently dropping them when flush fails" do
    described_class.append(kind: :operational, event: {
      "occurred_at" => Time.current.iso8601(6),
      "level" => "error",
      "role" => "worker",
      "hostname" => "host-a",
      "source" => "spec",
      "message" => "will fail to persist",
      "context" => {}
    }, durable: true)
    allow(OperationalLogEvent).to receive(:create!).and_raise(RuntimeError, "db unavailable")
    allow(Rails.logger).to receive(:error)

    expect {
      described_class.flush!(kinds: [ :operational ])
    }.not_to change(OperationalLogEvent, :count)

    expect(Rails.logger).to have_received(:error).with(a_string_matching(/flush failed for operational, 1 event\(s\) restored to buffer/))
    expect(described_class.recent(kind: :operational, limit: 10).size).to eq(1)
  end

  it "keeps durable spool files until persistence succeeds" do
    stream = Observability::EventStream.fetch(:operational)
    described_class.append(kind: :operational, event: {
      "occurred_at" => Time.current.iso8601(6),
      "level" => "error",
      "role" => "worker",
      "hostname" => "host-a",
      "source" => "spec",
      "message" => "survives failed flush",
      "context" => {}
    }, durable: true)
    allow(stream).to receive(:persist!).and_raise(RuntimeError, "db unavailable")

    described_class.flush!(kinds: [ :operational ])

    expect(OperationalLogEvent.count).to eq(0)
    expect(Dir.glob(File.join(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT"), "**", "*.claiming"))).not_to be_empty

    allow(stream).to receive(:persist!).and_call_original

    expect {
      described_class.flush!(kinds: [ :operational ])
    }.to change(OperationalLogEvent, :count).by(1)
    expect(Dir.glob(File.join(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT"), "**", "*.claiming"))).to be_empty
  end

  it "counts restored events dropped by the memory cap after a failed flush" do
    stream = Observability::EventStream.fetch(:performance)
    3.times do |index|
      described_class.append(kind: :performance, event: {
        "event" => PerformanceLogging::SLOW_PHASE_EVENT,
        "occurred_at" => Time.current.iso8601(6),
        "phase" => "restore-cap-#{index}"
      })
    end
    stub_const("Observability::EventSink::PERFORMANCE_MEMORY_LIMIT", 1)
    allow(stream).to receive(:persist!).and_raise(RuntimeError, "db unavailable")

    described_class.flush!(kinds: [ :performance ])

    expect(described_class.stats[:buffered][:performance]).to eq(1)
    expect(described_class.stats[:dropped][:performance]).to eq(2)
  end

  it "recovers stranded claiming spool files from dead processes" do
    dir = Pathname.new(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT")).join("operational", "host-a")
    FileUtils.mkdir_p(dir)
    claimed = dir.join("orphan.jsonl.12345.claiming")
    claimed.write(JSON.generate({
      "occurred_at" => Time.current.iso8601(6),
      "level" => "warn",
      "role" => "worker",
      "hostname" => "host-a",
      "source" => "spec",
      "message" => "recovered claimed spool",
      "context" => {}
    }))
    allow(Process).to receive(:kill).and_call_original
    allow(Process).to receive(:kill).with(0, 12_345).and_raise(Errno::ESRCH)

    expect {
      described_class.flush!(kinds: [ :operational ])
    }.to change(OperationalLogEvent, :count).by(1)
    expect(claimed).not_to exist
  end

  it "deletes successfully read spool claims with no parseable events" do
    dir = Pathname.new(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT")).join("operational", "host-a")
    FileUtils.mkdir_p(dir)
    dir.join("invalid.jsonl").write("{not-json}\n")

    expect {
      described_class.flush!(kinds: [ :operational ])
    }.not_to change(OperationalLogEvent, :count)
    expect(Dir.glob(File.join(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT"), "**", "*.claiming"))).to be_empty
    expect(Dir.glob(File.join(ENV.fetch("SYRUS_OBSERVABILITY_SPOOL_ROOT"), "**", "*.jsonl"))).to be_empty
  end

  it "persists heterogeneous insert_all rows for optional event fields" do
    job = Factories.job_record
    workflow = Workflow.create!(job: job, user: job.user, trigger_kind: "initial", agent_provider: "codex")
    step = workflow.steps.create!(kind: "prepare", position: 1)
    described_class.clear!(kind: :workflow_activity)
    WorkflowActivityEvent.delete_all

    described_class.append(kind: :workflow_activity, durable: true, event: {
      "occurred_at" => Time.current.iso8601(6),
      "event_type" => "workflow_started",
      "source" => "spec",
      "severity" => "info",
      "job_id" => job.id,
      "workflow_id" => workflow.id,
      "trigger_kind" => "initial",
      "workflow_state" => "running",
      "message" => "workflow started",
      "metadata" => {}
    })
    described_class.append(kind: :workflow_activity, durable: true, event: {
      "occurred_at" => Time.current.iso8601(6),
      "event_type" => "run_started",
      "source" => "spec",
      "severity" => "info",
      "job_id" => job.id,
      "workflow_id" => workflow.id,
      "step_id" => step.id,
      "step_kind" => "prepare",
      "message" => "run started",
      "metadata" => {}
    })

    expect {
      described_class.flush!(kinds: [ :workflow_activity ])
    }.to change(WorkflowActivityEvent, :count).by(2)
  end

  # Production wrote 9-row batches: the batching existed, the buffers never
  # filled, because every process flushed every 15 seconds regardless of how
  # little it held. These cover the two levers that fixed that -- flush on size
  # OR interval -- and the rate cap that keeps a slow database from generating
  # the writes that make it slower.
  describe "flush scheduling" do
    def buffer_performance(count)
      count.times do |i|
        described_class.append(kind: :performance, event: { "event" => "syrus.performance.slow_phase", "phase" => "p#{i}", "occurred_at" => Time.current.iso8601(6) })
      end
    end

    it "does not write a barely-filled buffer that has not waited out the interval" do
      buffer_performance(3)

      expect(described_class.flush_due?(:performance, now: Time.current)).to be false
    end

    it "writes as soon as the buffer reaches the size threshold, without waiting" do
      stub_const("Observability::EventSink::PERFORMANCE_RATE_LIMIT_PER_MINUTE", Observability::EventSink::FLUSH_THRESHOLD)
      buffer_performance(Observability::EventSink::FLUSH_THRESHOLD)

      expect(described_class.flush_due?(:performance, now: Time.current)).to be true
    end

    it "writes a small buffer once it has waited out the interval" do
      buffer_performance(3)

      overdue = Time.current + Observability::EventSink::FLUSH_INTERVAL + 1.second
      expect(described_class.flush_due?(:performance, now: overdue)).to be true
    end

    it "never writes an empty buffer, however overdue" do
      overdue = Time.current + 1.hour

      expect(described_class.flush_due?(:performance, now: overdue)).to be false
    end

    it "stops treating a kind as overdue once it has been flushed" do
      buffer_performance(3)
      described_class.flush!(kinds: [ :performance ])

      expect(described_class.flush_due?(:performance, now: Time.current)).to be false
    end

    it "flush_due! writes only the kinds that are actually due" do
      buffer_performance(2)

      expect { described_class.flush_due!(now: Time.current) }.not_to change(PerformanceLogEvent, :count)
      expect { described_class.flush_due!(now: Time.current + Observability::EventSink::FLUSH_INTERVAL + 1.second) }
        .to change(PerformanceLogEvent, :count).by(2)
    end
  end

  describe "rate limiting" do
    it "counts events past the per-minute ceiling as dropped instead of buffering them" do
      stub_const("Observability::EventSink::PERFORMANCE_RATE_LIMIT_PER_MINUTE", 5)

      8.times do |i|
        described_class.append(kind: :performance, event: { "event" => "syrus.performance.slow_sql", "phase" => "p#{i}", "occurred_at" => Time.current.iso8601(6) })
      end

      expect(described_class.stats[:buffered][:performance]).to eq(5)
      expect(described_class.stats[:dropped][:performance]).to eq(3)
    end

    it "refills the allowance in the next window" do
      stub_const("Observability::EventSink::PERFORMANCE_RATE_LIMIT_PER_MINUTE", 2)
      3.times { |i| described_class.append(kind: :performance, event: { "event" => "e", "phase" => "a#{i}", "occurred_at" => Time.current.iso8601(6) }) }

      travel_to(61.seconds.from_now) do
        described_class.append(kind: :performance, event: { "event" => "e", "phase" => "after", "occurred_at" => Time.current.iso8601(6) })
      end

      expect(described_class.stats[:buffered][:performance]).to eq(3)
    end

    # A durable kind is spooled to disk precisely because losing one is not
    # acceptable; sampling it would defeat the point of the spool.
    it "never drops a durable kind" do
      stub_const("Observability::EventSink::RATE_LIMIT_PER_MINUTE", 1)

      4.times do |i|
        described_class.append(kind: :operational, event: { "event" => "op", "message" => "m#{i}", "occurred_at" => Time.current.iso8601(6) }, durable: true)
      end

      expect(described_class.stats[:buffered][:operational]).to eq(4)
      expect(described_class.stats[:dropped][:operational]).to eq(0)
    end
  end
end
