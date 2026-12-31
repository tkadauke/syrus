require "rails_helper"

RSpec.describe OperationalLogIndex do
  before do
    prepare_search_tables
  end

  after do
    described_class.reset_freshness_check!
  end

  it "indexes and searches operational log events with filters" do
    matching = event(message: "grader failed with missing migration", level: "error", role: "worker", hostname: "host-a")
    event(message: "request finished", level: "info", role: "web", hostname: "host-b")

    described_class.upsert(matching)
    described_class.upsert(OperationalLogEvent.last)

    results = described_class.search(query: "migration", level: "error", role: "worker", hostname: "host-a")

    expect(results.map { |row| row[:operational_log_event_id] }).to eq([ matching.id ])
    expect(results.first).to include(
      level: "error",
      role: "worker",
      hostname: "host-a",
      message: "grader failed with missing migration"
    )
  end

  it "searches messages containing FTS5-significant punctuation without raising" do
    namespaced = event(message: "SolidCable::TrimJob 0.7ms executions=1 queue_name=default")
    key_value = event(message: "job_id=42 workflow_id=7 run_id=3")
    path = event(message: "POST /api/v1/app/performance_events 202 7.7ms")
    [ namespaced, key_value, path ].each { |record| described_class.upsert(record) }

    expect(described_class.search(query: "SolidCable::TrimJob").map { |row| row[:operational_log_event_id] }).to eq([ namespaced.id ])
    expect(described_class.search(query: "job_id=42").map { |row| row[:operational_log_event_id] }).to eq([ key_value.id ])
    expect(described_class.search(query: "/api/v1/app/performance_events").map { |row| row[:operational_log_event_id] }).to eq([ path.id ])
  end

  it "returns recent rows without an FTS query" do
    older = event(message: "older event", occurred_at: 2.hours.ago)
    newer = event(message: "newer event", occurred_at: 5.minutes.ago)
    described_class.upsert(older)
    described_class.upsert(newer)

    expect(described_class.search(since: 3.hours.ago).map { |row| row[:operational_log_event_id] }).to eq([ newer.id, older.id ])
  end

  it "sorts indexed log rows by requested columns" do
    alpha = event(message: "alpha event", level: "info", occurred_at: 10.minutes.ago)
    beta = event(message: "beta event", level: "error", occurred_at: 5.minutes.ago)
    [ beta, alpha ].each { |record| described_class.upsert(record) }

    results = described_class.search(since: 1.hour.ago, sort: "message", direction: "asc")

    expect(results.map { |row| row[:operational_log_event_id] }).to eq([ alpha.id, beta.id ])
  end

  it "memoizes table availability instead of re-querying sqlite_master on every call" do
    described_class.reset_availability_cache!
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      queries << payload[:sql].to_s if payload[:sql].to_s.include?("sqlite_master")
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      expect(described_class.available?).to be(true)
      expect(queries).not_to be_empty
      queries.clear
      3.times { expect(described_class.available?).to be(true) }
    end

    expect(queries).to be_empty
  end

  it "recomputes availability after an explicit cache reset" do
    expect(described_class.available?).to be(true)

    SearchRecord.connection.execute("DROP TABLE IF EXISTS operational_log_fts")
    described_class.reset_availability_cache!

    expect(described_class.available?).to be(false)
  end

  it "does not trigger a rebuild when the local index already reflects the latest primary-DB event" do
    described_class.reset_freshness_check!
    recent = event(message: "already fresh", occurred_at: 1.minute.ago)
    described_class.upsert(recent)

    expect(upsert_query_count { described_class.search(since: 1.hour.ago) }).to eq(0)
  end

  it "self-heals a local index that fell behind the primary DB (e.g. a compute-tier worker that never runs indexing jobs)" do
    described_class.reset_freshness_check!
    stale_seed = event(message: "seeded at container boot", occurred_at: 50.minutes.ago)
    described_class.upsert(stale_seed)

    missed = event(message: "written elsewhere, never indexed on this host", occurred_at: 1.minute.ago)

    results = described_class.search(since: 1.hour.ago)

    expect(results.map { |row| row[:operational_log_event_id] }).to include(missed.id)
  end

  it "rebuilds in batched transactions instead of one transaction per row" do
    events = [ event(message: "first", occurred_at: 1.minute.ago) ]
    AppSetting.current # Warm the retention settings before measuring transactions.
    transaction_count = 0
    callback = lambda do |event|
      transaction_count += 1 if event.payload[:name] == "TRANSACTION"
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.rebuild!
      baseline = transaction_count
      9.times { |i| events << event(message: "event #{i}", occurred_at: (i + 2).minutes.ago) }
      transaction_count = 0
      described_class.rebuild!
      expect(transaction_count).to eq(baseline), "rebuilding one batch must not open a transaction per event"
    end

    results = described_class.search(since: 1.hour.ago)
    expect(results.map { |row| row[:operational_log_event_id] }).to match_array(events.map(&:id))
  end

  it "splits inserts when individually valid rows exceed the byte ceiling together" do
    stub_const("SearchIndexWriteLimits::MAX_BATCH_BYTES", 100)
    events = 3.times.map { |index| event(message: "event-#{index}-#{'x' * 60}", context: {}) }

    expect(upsert_query_count { described_class.upsert_many(events) }).to eq(events.size)
    expect(indexed_event_ids).to match_array(events.map(&:id))
  end

  it "indexes a visible prefix and warns when one row exceeds the ceiling" do
    stub_const("SearchIndexWriteLimits::MAX_ROW_BYTES", 90)
    oversized = event(message: "searchable-prefix #{'x' * 200} omitted-suffix", context: {})

    allow(Rails.logger).to receive(:warn).and_call_original
    described_class.upsert_many([ oversized ])

    expect(Rails.logger).to have_received(:warn).with(a_string_including("record_id=#{oversized.id}", "limit=#{SearchIndexWriteLimits::MAX_ROW_BYTES}")).at_least(:once)
    fields = SearchRecord.connection.select_rows(
      "SELECT message, context_text, context_json FROM operational_log_fts WHERE operational_log_event_id = #{oversized.id}"
    ).sole
    expect(fields.sum(&:bytesize)).to be <= SearchIndexWriteLimits::MAX_ROW_BYTES
    expect(described_class.search(query: "searchable-prefix", since: 1.hour.ago)).not_to be_empty
    expect(described_class.search(query: "omitted-suffix", since: 1.hour.ago)).to be_empty
  end

  it "clamps an oversized explicit rebuild batch size" do
    stub_const("SearchIndexWriteLimits::MAX_BATCH_ROWS", 2)
    events = 3.times.map { |i| event(message: "clamped rebuild #{i}") }
    # upsert_many independently caps writes, so small inserts alone cannot prove reads are bounded.
    read_batches = []
    write_batches = []
    capture_reads = lambda do |event|
      read_batches << event.payload[:record_count] if event.payload[:class_name] == OperationalLogEvent.name
    end
    capture_writes = lambda do |event|
      write_batches << event.payload[:affected_rows] if event.payload[:sql].match?(/INSERT .*INTO operational_log_fts/i)
    end

    ActiveSupport::Notifications.subscribed(capture_reads, "instantiation.active_record") do
      ActiveSupport::Notifications.subscribed(capture_writes, "sql.active_record") do
        described_class.rebuild!(batch_size: 10_000)
      end
    end

    expect(read_batches).not_to be_empty
    expect(read_batches).to all(be <= SearchIndexWriteLimits::MAX_BATCH_ROWS)
    expect(write_batches.sum).to eq(events.size)
    expect(write_batches).to all(be <= SearchIndexWriteLimits::MAX_BATCH_ROWS)
    expect(indexed_event_ids).to match_array(events.map(&:id))
    expect(described_class.search(query: "clamped", since: 1.hour.ago)).not_to be_empty
  end

  it "only re-checks freshness once per FRESHNESS_CHECK_INTERVAL" do
    described_class.reset_freshness_check!
    event(message: "seed", occurred_at: 1.minute.ago)

    # The empty local index is stale relative to the seeded primary-DB event,
    # so the first search triggers a rebuild. The next two
    # searches happen inside the same freshness-check interval and must not
    # repeat it.
    freeze_time do
      expect(upsert_query_count { described_class.search(since: 1.hour.ago) }).to be_positive
      event(message: "newer", occurred_at: Time.current)
      expect(upsert_query_count { 2.times { described_class.search(since: 1.hour.ago) } }).to eq(0)
    end
  end

  it "filters by upper time bound, app revision, limit, and offset" do
    old_revision = event(message: "old revision", occurred_at: 40.minutes.ago, app_revision: "old-sha")
    older = event(message: "older current", occurred_at: 30.minutes.ago, app_revision: "current-sha")
    newer = event(message: "newer current", occurred_at: 10.minutes.ago, app_revision: "current-sha")
    [ old_revision, older, newer ].each { |record| described_class.upsert(record) }

    results = described_class.search(
      since: 1.hour.ago,
      until_time: 5.minutes.ago,
      app_revision: "current-sha",
      limit: 1,
      offset: 1
    )

    expect(results.map { |row| row[:operational_log_event_id] }).to eq([ older.id ])
  end

  it "compresses contiguous delete batches into rowid ranges" do
    events = 3.times.map { |index| event(message: "contiguous #{index}") }
    events.each { |record| described_class.upsert(record) }

    delete_sql = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      delete_sql << payload[:sql] if payload[:sql].match?(/DELETE FROM .?operational_log_fts/i)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.delete_many(events.map(&:id))
    end

    expect(delete_sql.sole).to match(/rowid.*BETWEEN/i)
    expect(delete_sql.sole.count("?")).to be <= 2 # Only the range endpoints need binds.
    expect(indexed_event_ids).to be_empty
  end

  it "keeps sparse delete batches precise while still using compact ranges" do
    first = event(message: "sparse first")
    second = event(message: "sparse second")
    third = event(message: "sparse third")
    fourth = event(message: "sparse fourth")
    [ first, second, third, fourth ].each { |record| described_class.upsert(record) }

    delete_sql = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      delete_sql << payload[:sql] if payload[:sql].match?(/DELETE FROM .?operational_log_fts/i)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.delete_many([ first.id, second.id, fourth.id ])
    end

    expect(delete_sql.sole).to match(/rowid.*BETWEEN/i)
    expect(delete_sql.sole.count("?")).to be <= 3 # Two endpoints and one isolated id.
    expect(indexed_event_ids).to eq([ third.id ])
  end

  def upsert_query_count
    count = 0
    callback = lambda do |_name, _started, _finished, _id, payload|
      count += 1 if payload[:sql].match?(/INSERT .*INTO .?operational_log_fts/i)
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  def indexed_event_ids
    SearchRecord.connection.select_values("SELECT operational_log_event_id FROM operational_log_fts ORDER BY operational_log_event_id").map(&:to_i)
  end

  def event(**attrs)
    OperationalLogEvent.create!({
      occurred_at: Time.current,
      level: "info",
      role: "worker",
      hostname: "host-a",
      source: "spec",
      message: "message",
      context: { "token" => "token=[REDACTED]" }
    }.merge(attrs))
  end

  def prepare_search_tables
    SearchRecord.connection.execute("DROP TABLE IF EXISTS operational_log_fts")
    SearchRecord.connection.execute(<<~SQL)
      CREATE VIRTUAL TABLE operational_log_fts
      USING fts5(
        message,
        context_text,
        context_json UNINDEXED,
        operational_log_event_id UNINDEXED,
        occurred_at UNINDEXED,
        level UNINDEXED,
        role UNINDEXED,
        hostname UNINDEXED,
        app_revision UNINDEXED,
        pid UNINDEXED,
        source UNINDEXED,
        job_id UNINDEXED,
        workflow_id UNINDEXED,
        run_id UNINDEXED,
        request_id UNINDEXED,
        tokenize = 'porter unicode61'
      )
    SQL
  end
end
