require "rails_helper"

RSpec.describe FlushObservabilityEventsJob do
  it "flushes buffered events and deletes expired performance log events" do
    stale = PerformanceLogEvent.create!(occurred_at: PerformanceLogEvent.retention_window.ago - 1.hour, event_name: "sql", payload: {})
    fresh = PerformanceLogEvent.create!(occurred_at: 1.hour.ago, event_name: "sql", payload: {})

    expect(Observability::EventSink).to receive(:flush!)

    described_class.new.perform

    expect(PerformanceLogEvent.exists?(stale.id)).to eq(false)
    expect(PerformanceLogEvent.exists?(fresh.id)).to eq(true)
  end

  it "suppresses performance logging while flushing and pruning observability events" do
    allow(PerformanceLogging).to receive(:suppress).and_call_original
    allow(Observability::EventSink).to receive(:flush!)

    described_class.new.perform

    expect(PerformanceLogging).to have_received(:suppress)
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
    index = double("browser error index", prune_before: 2)

    described_class.new.send(:prune_expired_index, index, 1.day.ago)

    expect(index).to have_received(:prune_before)
      .with(kind_of(ActiveSupport::TimeWithZone), limit: 2)
      .exactly(2).times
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
