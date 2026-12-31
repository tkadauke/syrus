require "rails_helper"

RSpec.describe FlushObservabilityEventsJob do
  it "flushes buffered events and deletes expired performance log events" do
    stale = PerformanceLogEvent.create!(occurred_at: PerformanceLogEvent.retention_window.ago - 1.hour, event_name: "sql", payload: {})
    fresh = PerformanceLogEvent.create!(occurred_at: 1.hour.ago, event_name: "sql", payload: {})

    revision = SecureRandom.hex(8)
    Observability::EventSink.append(kind: :performance, event: {
      "event" => PerformanceLogging::SLOW_PHASE_EVENT, "occurred_at" => Time.current.iso8601(6),
      "app_revision" => revision, "phase" => "dashboard_payload", "duration_ms" => 1250.0
    })

    expect { described_class.perform_now }.to change { PerformanceLogEvent.exists?(app_revision: revision) }.from(false).to(true)

    expect(PerformanceLogEvent.exists?(stale.id)).to eq(false)
    expect(PerformanceLogEvent.exists?(fresh.id)).to eq(true)
  end

  it "keeps pruning the remaining tables when one prune loses a lock race" do
    allow(Observability::EventSink).to receive(:flush!)
    allow(RetentionPruner).to receive(:call).and_call_original
    allow(RetentionPruner).to receive(:call).with(hash_including(scope: satisfy { |scope| scope.klass == PerformanceLogEvent }))
      .and_raise(ActiveRecord::LockWaitTimeout)

    expect { described_class.new.perform }.not_to raise_error
    expect(RetentionPruner).to have_received(:call).with(hash_including(scope: satisfy { |scope| scope.klass == WorkflowActivityEvent }))
  end

  it "suppresses performance logging while flushing and pruning observability events" do
    suppressed = []
    allow(Observability::EventSink).to receive(:flush!) { suppressed << PerformanceLogging.suppressed? }

    described_class.new.perform

    expect(suppressed).not_to be_empty
    expect(suppressed).to all(be(true))
  end

  it "claims expired performance rows through the same pruner as the retention sweep" do
    allow(Observability::EventSink).to receive(:flush!)
    allow(RetentionPruner).to receive(:call).and_call_original
    expect(RetentionPruner).to receive(:call).with(
      scope: satisfy { |scope| scope.klass == PerformanceLogEvent },
      batch_size: described_class::DELETE_BATCH_SIZE,
      max_batches: described_class::MAX_DELETE_BATCHES
    ).and_call_original

    described_class.new.perform
  end

  it "bounds expired log deletes per run" do
    stub_const("FlushObservabilityEventsJob::DELETE_BATCH_SIZE", 2)
    stub_const("FlushObservabilityEventsJob::MAX_DELETE_BATCHES", 1)
    stale = 3.times.map { PerformanceLogEvent.create!(occurred_at: PerformanceLogEvent.retention_window.ago - 1.hour, event_name: "sql", payload: {}) }
    allow(Observability::EventSink).to receive(:flush!)

    described_class.new.perform

    remaining_ids = PerformanceLogEvent.where(id: stale.map(&:id)).pluck(:id)
    expect(remaining_ids.size).to eq(1)
  end

  it "bounds browser error index pruning per run" do
    stub_const("FlushObservabilityEventsJob::DELETE_BATCH_SIZE", 2)
    stub_const("FlushObservabilityEventsJob::MAX_DELETE_BATCHES", 2)
    SearchRecord.connection.execute(SyrusSearchDatabaseTasks::BUILT_IN_TABLE_SQL.fetch("browser_error_fts"))
    BrowserErrorIndex.reset_availability_cache!
    SearchRecord.transaction(requires_new: true) do
      SearchRecord.connection.execute("DELETE FROM browser_error_fts")
      cutoff = BrowserErrorEvent::RETENTION.ago
      user = Factories.user
      budget = described_class::DELETE_BATCH_SIZE * described_class::MAX_DELETE_BATCHES
      stale = (budget + 1).times.map do |index|
        event = BrowserErrorEvent.create!(user: user, occurred_at: cutoff - (index + 1).hours,
          fingerprint: "expired-#{index}", name: "TypeError", message: "expiredneedle")
        BrowserErrorIndex.upsert(event)
        event.id
      end
      search = -> { BrowserErrorIndex.search(query: "expiredneedle", since: cutoff - 1.day) }
      expect(search.call).to match_array(stale)

      described_class.perform_now

      expect(search.call.size).to eq(stale.size - budget)
      raise ActiveRecord::Rollback
    end
  ensure
    BrowserErrorIndex.reset_availability_cache!
  end

  it "deletes expired backend exception events" do
    stale = BackendExceptionEvent.create!(occurred_at: BackendExceptionEvent::RETENTION.ago - 1.hour, source: "active_job", exception_class: "RuntimeError", message: "old")
    fresh = BackendExceptionEvent.create!(occurred_at: 1.hour.ago, source: "active_job", exception_class: "RuntimeError", message: "new")
    allow(Observability::EventSink).to receive(:flush!)

    described_class.new.perform

    expect(BackendExceptionEvent.exists?(stale.id)).to eq(false)
    expect(BackendExceptionEvent.exists?(fresh.id)).to eq(true)
  end

  it "deletes expired MCP startup phase events" do
    stale = McpStartupPhaseEvent.create!(
      McpStartupPhaseEvent.from_event_hash(
        "occurred_at" => (McpStartupPhaseEvent::RETENTION.ago - 1.hour).iso8601,
        "phase" => "agent_process_spawn",
        "source" => "agent"
      )
    )
    fresh = McpStartupPhaseEvent.create!(
      McpStartupPhaseEvent.from_event_hash(
        "occurred_at" => 1.hour.ago.iso8601,
        "phase" => "agent_process_spawn",
        "source" => "agent"
      )
    )
    allow(Observability::EventSink).to receive(:flush!)

    described_class.new.perform

    expect(McpStartupPhaseEvent.exists?(stale.id)).to eq(false)
    expect(McpStartupPhaseEvent.exists?(fresh.id)).to eq(true)
  end
end
