require "rails_helper"
require_relative "support/external_reader"
require_relative "support/postgresql_commands"
require "sqlite3"
require "pg"

RSpec.describe DataInvariants::Incremental, type: :request do
  let(:admin) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: admin) }
  include_context "authorized external invariant reader"
  let(:rule) { target.rules.create!(name: "Accounts") }
  let(:filing) do
    { job_mode: "automatic", job_policy_user_id: admin.id, job_settings: {
      "repository_id" => Factories.repository(user: admin).id, "requested_outcome" => "prevent_future_instances",
      "prompt_template" => "Check the writer", "confirmations" => 2, "minimum_age_seconds" => 300,
      "grouping_key" => "rule", "max_violations" => 3, "max_evidence_bytes" => 512,
      "cooldown_seconds" => 600, "max_active_jobs" => 1
    } }
  end
  let(:database) { target.database(context: context) }
  let(:client) { double("client") }
  let(:engine) { "mysql" }
  let(:cursor) { { "strategy" => "append_only", "columns" => [ "id" ], "overlap" => 2 } }
  let(:pagination) { { "columns" => [ "id" ], "page_size" => 1 } }
  let(:query) do
    { adapter: engine, sql: "SELECT id FROM accounts", identity_columns: [ "id" ],
      pagination: pagination, cursor: cursor }
  end
  let(:statements) { [] }
  let(:after_read) { ->(_) { } }

  around do |example|
    @db = SQLite3::Database.new(":memory:")
    @db.execute_batch("CREATE TABLE accounts (id INTEGER, updated_at REAL);
      INSERT INTO accounts VALUES (1, 100), (4, 99), (6, 100), (8, 110);")
    example.run
  ensure
    @db.close
  end

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(target, any_args).and_return(database)
    # Reuse the driver's two-pass fixture for the activation preview.
    allow(database).to receive(:preview) do |sql, binds:, timeout_ms:, on_columns:, **, &block|
      database.verify(sql, binds: binds, timeout_ms: timeout_ms, on_columns: on_columns, &block)
    end
    allow(database).to receive(:source_current?).and_return(true)
    allow(database).to receive(:with_client).and_yield(client, source)
    allow(database).to receive(:observe).and_return("epoch" => "100.125")
    allow(client).to receive(:query)
    allow(client).to receive(:prepare) do |sql|
      statement = double("statement", close: nil)
      allow(statement).to receive(:execute) { |*values, **| execute(sql, values) }
      statement
    end
  end

  # Execute the generated predicates and driver binds locally. Advance the
  # source between reads to exercise bounds independently of snapshot isolation.
  def execute(sql, values)
    statements << [ sql, values ]
    fields, *data = @db.execute2(sql, values)
    result = double("result", fields: fields, check: true, clear: nil)
    allow(result).to receive(:each) do |&block|
      data.each do |values|
        row = fields.zip(values).to_h
        row["updated_at"] = Time.at(row["updated_at"]).utc if row["updated_at"]
        block.call(row)
      end
      after_read.call(fields)
    end
    result
  end

  def publish
    DataInvariants::RuleVersions.publish!(rule: rule, context: context,
      expected_number: rule.versions.count, **query)
    DataInvariants::RuleActivation.new(rule, context).activate!(version_id: rule.current_version.id, operation: "full_reset")
    rule.reload
  end

  def run_check(record = DataInvariants::Scheduler.manual!(rule, user: admin))
    DataInvariants::CheckJob.perform_now(record.id)
    record.reload
  end

  def request_check(**params)
    post "/api/v1/admin/data_invariants/rules/#{rule.id}/checks", params: params, as: :json,
      headers: { "Authorization" => "Bearer #{admin.generate_api_token!}" }
  end

  def activate(operation, from: nil, version: rule.current_version)
    post "/api/v1/admin/data_invariants/rules/#{rule.id}/activate",
      params: { operation: operation, version_id: version.id, from_check_id: from }, as: :json,
      headers: { "Authorization" => "Bearer #{admin.generate_api_token!}" }
  end

  it "suspends scheduling when the append-only high key changes from integer to text" do
    publish
    rule.update!(filing)
    first = run_check
    @db.execute_batch("DROP TABLE accounts; CREATE TABLE accounts (id TEXT); INSERT INTO accounts VALUES ('9');")

    expect(run_check).to have_attributes(state: "failed", failure: { "code" => "schema_drift" })
    expect(rule.reload.state).to eq("invalid")
    get "/api/v1/admin/data_invariants/rules", headers: { "Authorization" => "Bearer #{admin.generate_api_token!}" }
    expect(response.parsed_body.fetch("rules").sole).to include("observability" => "suspended",
      "invalid_reason" => { "code" => "schema_drift", "version_id" => first.rule_version_id },
      "recovery" => be_present, "automatic_job_filing_eligible" => false)
    expect { DataInvariants::Callbacks.on_tick }.not_to change(rule.checks, :count)
  end

  it "suspends observation and filing eligibility without losing a check, episode, cursor or version on rapid re-enable" do
    publish
    rule.update!(filing)
    first = run_check
    history = first.attributes
    episodes = rule.violations.order(:id).map(&:attributes)
    queued = DataInvariants::Scheduler.manual!(rule, user: admin)
    expect(rule.automatic_job_filing_eligible?).to be(true)
    post "/api/v1/admin/data_invariants/rules/#{rule.id}/disable",
      headers: { "Authorization" => "Bearer #{admin.generate_api_token!}" }
    expect(response.parsed_body.fetch("rule")).to include("state" => "disabled", "observability" => "suspended",
      "automatic_job_filing_eligible" => false, "job_policy" => "automatic")
    expect(rule.reload.automatic_job_filing_eligible?).to be(false)
    expect { DataInvariants::Callbacks.on_tick }.not_to change(rule.checks, :count)
    expect(rule.violations.order(:id).map(&:attributes)).to eq(episodes)
    expect(first.reload.attributes).to eq(history)
    expect(rule.versions.sole.id).to eq(first.rule_version_id)
    activate("resume")
    expect(response.status).to eq(200)
    expect(response.parsed_body.fetch("rule")).to include("automatic_job_filing_eligible" => true)
    expect(run_check(queued).state).to eq("disabled")
    expect(run_check.cursor_lower).to eq([ 6 ])
  end

  it "replays the selected completed bound until successful, then returns to ordinary cursor movement" do
    publish
    first = run_check
    @db.execute("INSERT INTO accounts VALUES (12, 112)")
    run_check
    DataInvariants::RuleActivation.disable!(rule)
    activate("rewind", from: first.id + 100)
    expect(response.status).to eq(422)
    activate("rewind", from: first.id)
    expect(response.status).to eq(200)
    interrupted = DataInvariants::Scheduler.manual!(rule, user: admin)
    expect(interrupted.cursor_lower).to eq([ 6 ])
    interrupted.cancel!
    expect(run_check.cursor_lower).to eq([ 6 ])
    expect(run_check.cursor_lower).to eq([ 10 ])
    DataInvariants::RuleActivation.disable!(rule)
    activate("full_reset")
    expect(run_check.cursor_lower).to be_nil
    expect(run_check.cursor_lower).to eq([ 10 ])
  end

  it "keeps the old version live until a compatible version passes the bounded test with an explicit decision" do
    publish
    first = run_check
    candidate = DataInvariants::RuleVersions.publish!(rule: rule, context: context, expected_number: 1, **query)
    expect(run_check.rule_version_id).to eq(first.rule_version_id)
    activate(nil)
    expect(response.status).to eq(422)
    allow(database).to receive(:preview).and_raise(DataInvariants::Database::InvalidSql)
    activate("resume")
    expect(response.status).to eq(422)
    expect(rule.reload).to have_attributes(state: "enabled", active_version_id: first.rule_version_id)
    allow(database).to receive(:preview) do |sql, binds:, timeout_ms:, on_columns:, **, &block|
      database.verify(sql, binds: binds, timeout_ms: timeout_ms, on_columns: on_columns, &block)
    end
    activate("resume")
    expect(response.status).to eq(200)
    expect(run_check).to have_attributes(rule_version_id: candidate.id, cursor_lower: [ 6 ])
    cursor["overlap"] = 0
    DataInvariants::RuleVersions.publish!(rule: rule, context: context, expected_number: 2, **query)
    activate("resume")
    expect(response.status).to eq(422)
    expect(rule.reload.active_version_id).to eq(candidate.id)
    activate("full_reset")
    expect(run_check.cursor_lower).to be_nil
  end

  # During each read the previous page is still the committed checkpoint.
  def run_with_fingerprints(&during_read)
    pages = []
    allow(after_read).to receive(:call) do |fields|
      checkpoint = rule.checks.last.page_checkpoint
      pages << checkpoint.fetch("fingerprints") if checkpoint
      during_read&.call(fields)
    end
    check = run_check
    pages << check.page_checkpoint.fetch("fingerprints")
    expect(pages.size).to eq(check.pages_completed)
    expect(pages.map(&:size)).to all(be <= pagination.fetch("page_size"))
    expect(pages.flatten.uniq.size).to eq(check.rows_processed)
    [ check, pages.flatten ]
  end

  it "rejects a legacy evidence cursor without copying a previous bound or scanning" do
    query.merge!(sql: "SELECT id, id AS amount FROM accounts", cursor: cursor.merge("columns" => [ "amount" ]))
    publish
    expect(run_check.cursor_upper).to eq([ 8 ])
    version = rule.current_version
    # Reproduce an older published snapshot without bypassing validation for new drafts.
    rule.versions.where(id: version.id).update_all(evaluation: version.evaluation.merge("evidence_columns" => [ "amount" ]))

    expect(database).not_to receive(:scan)
    expect(run_check).to have_attributes(state: "failed", failure: { "code" => "rejected" },
      cursor_lower: nil, cursor_upper: nil, pages_completed: 0)
  end

  it "bounds before reading, replays late keys and keeps identity fingerprints stable" do
    publish
    inserted = false
    first, original = run_with_fingerprints do |fields|
      if fields == [ "high_key" ] && !inserted
        @db.execute("INSERT INTO accounts VALUES (9, 103)")
        inserted = true
      end
    end
    expect(first).to have_attributes(state: "completed", cursor_lower: nil, cursor_upper: [ 8 ], rows_processed: 4)
    @db.execute("INSERT INTO accounts VALUES (7, 99)")
    second, replay = run_with_fingerprints
    expect(second).to have_attributes(cursor_lower: [ 6 ], cursor_upper: [ 9 ], rows_processed: 4)
    expect(original & replay).to have_attributes(size: 2)
    expect(second.occurrences.pluck(:fingerprint)).to match_array(original | replay)
    expect(rule.violations.where(detection_count: 2).pluck(:fingerprint)).to match_array(original)
    expect(second.observations["cursor"]).to include("previous_check_id" => first.id, "overlap" => 2)
  end

  it "keeps historical bad rows after a prevention-only fix and resolves only confirmed repairs" do
    cursor["overlap"] = 0
    publish
    run_check
    # The writer now prevents new bad accounts. No historical data was repaired.
    second = run_check
    expect(second).to have_attributes(rows_processed: 0, violation_count: 4, outcome: "violations")
    expect(rule.violations.unresolved.count).to eq(4)
    repaired = rule.violations.order(:id).first
    @db.execute("DELETE FROM accounts WHERE id = 1")
    third = run_check
    expect(third).to have_attributes(rows_processed: 0, violation_count: 3)
    expect(repaired.reload).to have_attributes(resolved_at: be_present, resolution_reason: "targeted check #{third.id}")
    expect(rule.violations.unresolved.pluck(:detection_count)).to eq([ 3, 3, 3 ])
  end

  it "rotates bounded probes and never infers absence for identities outside the batch" do
    stub_const("DataInvariants::Resolution::BATCH_SIZE", 2)
    cursor["overlap"] = 0
    publish
    run_check
    @db.execute("DELETE FROM accounts WHERE id = 6")
    expect(run_check.violation_count).to eq(2)
    expect(rule.violations.unresolved.count).to eq(4)
    expect(run_check.violation_count).to eq(1)
    expect(rule.violations.unresolved.count).to eq(3)
  end

  it "binds composite text identities, discriminators and rule parameters before scanning candidates" do
    query.merge!(sql: "SELECT id, label FROM accounts WHERE id > ?", pagination: nil,
      identity_columns: [ "label" ], discriminator_column: "id",
      parameters: [ { "name" => "minimum", "type" => "integer", "value" => 0 } ])
    @db.execute("ALTER TABLE accounts ADD COLUMN label TEXT")
    @db.execute("UPDATE accounts SET label = ?", [ "private'key" ])
    publish
    run_check
    statements.clear
    check = run_check
    expect(check).to have_attributes(state: "completed", cursor_lower: [ 6 ], cursor_upper: [ 8 ])
    statements.each { |sql, _| expect(sql).not_to include("private") }
    probe = statements.index { |_, binds| binds.include?("private'key") }
    expect(probe).to be_present
    sql, values = statements.fetch(probe)
    expect(sql).to match(/label\s*=.*id\s*=.*LIMIT/i)
    expect(values).to eq([ 0, "private'key", 1, "private'key", 4, "private'key", 6, "private'key", 8, 5 ])
    expect(statements.take(probe).map(&:first)).to include(a_string_matching(/MAX/i))
    candidates = statements.index { |_, binds| binds == [ 0, *check.cursor_lower, *check.cursor_upper ] }
    expect(candidates).to be > probe
  end

  it "discards targeted absence when a later statement fails, the source changes or the check stops" do
    publish
    run_check
    @db.execute("DELETE FROM accounts WHERE id = 1")
    [ -> { raise Mysql2::Error::TimeoutError }, -> { raise Mysql2::Error },
      -> { allow(database).to receive(:source_current?).and_return(false) },
      -> { rule.checks.last.cancel! }, -> { rule.update!(enabled: false) } ].each do |interrupt|
      reads = 0
      allow(after_read).to receive(:call) do |fields|
        next unless fields == [ "id" ]

        reads += 1
        interrupt.call if reads == 2
      end
      expect(run_check.outcome).to eq("unknown")
      expect(reads).to be >= 2
      expect(rule.violations.unresolved.count).to eq(4)
      allow(database).to receive(:source_current?).and_return(true)
    end
  end

  it "rejects an overfull targeted result without resolving missing identities" do
    publish
    run_check
    @db.execute("DELETE FROM accounts WHERE id = 1")
    @db.execute("INSERT INTO accounts VALUES (8, 110), (8, 110)")
    expect(run_check).to have_attributes(state: "failed", pages_completed: 0)
    expect(rule.violations.unresolved.count).to eq(4)
  end

  it "schedules an independent complete scan that finds late rows without moving the watermark" do
    cursor["reconcile_interval_seconds"] = 600
    publish
    original = run_check
    @db.execute("DELETE FROM accounts WHERE id = 1")
    @db.execute("INSERT INTO accounts VALUES (2, 99), (12, 99)")
    DataInvariants::Scheduler.schedule_due!
    full = run_check(rule.checks.last)
    expect(full).to have_attributes(trigger_kind: "reconciliation", state: "completed", rows_processed: 5,
      cursor_lower: nil, cursor_upper: nil)
    expect(rule.violations.unresolved.count).to eq(5)
    expect(rule.violations.order(:id).first.resolution_reason).to eq("complete check #{full.id}")
    DataInvariants::Scheduler.schedule_due!
    normal = run_check(rule.checks.last)
    expect(normal).to have_attributes(trigger_kind: "scheduled", cursor_lower: [ 6 ])
    expect(normal.observations.dig("cursor", "previous_check_id")).to eq(original.id)
    expect { DataInvariants::Scheduler.schedule_due! }.not_to change(rule.checks, :count)
    full.update_columns(created_at: 601.seconds.ago)
    expect { DataInvariants::Scheduler.schedule_due! }.to change(rule.checks, :count).by(1)
    expect(rule.checks.last).to be_reconciliation
  end

  it "keeps every episode open when full reconciliation exceeds the check budget" do
    cursor["reconcile_interval_seconds"] = 600
    rule.update!(max_rows: 4)
    publish
    run_check
    @db.execute("DELETE FROM accounts WHERE id = 1")
    @db.execute("INSERT INTO accounts VALUES (10, 99), (12, 99)")
    full = run_check(DataInvariants::Scheduler.due!(rule))
    expect(full).to have_attributes(outcome: "unknown", failure: { "code" => "limit_exceeded" })
    expect(rule.violations.order(:id).first.resolved_at).to be_nil
  end

  it "leaves absent episodes open when reconciliation resumes on a new snapshot" do
    cursor["reconcile_interval_seconds"] = 600
    publish
    run_check
    @db.execute("DELETE FROM accounts WHERE id = 1")
    full = DataInvariants::Scheduler.due!(rule)
    allow(after_read).to receive(:call) do
      raise Mysql2::Error if full.reload.pages_completed == 1
    end
    expect(run_check(full)).to have_attributes(state: "queued", pages_completed: 1)
    allow(after_read).to receive(:call)
    expect(run_check(full)).to have_attributes(state: "completed", rows_processed: 3)
    expect(rule.violations.unresolved.count).to eq(4)
  end

  it "rejects limited incremental SQL even without pagination and preserves historical episodes" do
    cursor["reconcile_interval_seconds"] = 600
    query[:pagination] = nil
    publish
    run_check
    [ "LIMIT 1", "FETCH FIRST 1 ROW ONLY" ].each do |limit|
      query[:sql] = "SELECT id FROM accounts #{limit}"
      expect { publish }.to raise_error(DataInvariants::Database::Rejected)
    end
    expect(rule.versions.count).to eq(1)
    expect(rule.violations.unresolved.count).to eq(4)
  end

  it "counts candidates from every explicit resume once while recording fresh confirmations" do
    publish
    check = DataInvariants::Scheduler.manual!(rule, user: admin)
    [ 1, 2 ].each do |pages|
      allow(after_read).to receive(:call) do
        raise DataInvariants::Database::Rejected if check.reload.pages_completed == pages
      end
      expect(run_check(check)).to have_attributes(state: "failed", pages_completed: pages)
      check = DataInvariants::Scheduler.manual!(rule, user: admin, operation: "resume", from_check_id: check.id)
    end
    allow(after_read).to receive(:call)
    expect(run_check(check)).to have_attributes(state: "completed", rows_processed: 4, violation_count: 4)
    expect(check.occurrences.count).to eq(4)
  end

  it "keeps a failed interval out of the watermark and explicitly resumes its frozen pages" do
    publish
    first = run_check
    @db.execute("INSERT INTO accounts VALUES (10, 102)")
    allow(after_read).to receive(:call) do |fields|
      raise Mysql2::Error, "interrupted" if fields == [ "id" ] && rule.checks.last.pages_completed == 1
    end
    partial = run_check
    expect(partial.state).to eq("queued")
    expect(run_check(partial)).to have_attributes(state: "unavailable", pages_completed: 1, cursor_upper: [ 10 ])
    candidate = DataInvariants::Scheduler.manual!(rule, user: admin)
    expect(candidate.cursor_lower).to eq([ 6 ])
    expect(candidate.observations["cursor"]["previous_check_id"]).to eq(first.id)
    expect(DataInvariants::Scheduler.manual!(rule, user: admin).failure).to eq("code" => "cursor_busy")
    candidate.cancel!
    @db.execute("INSERT INTO accounts VALUES (11, 103)")
    allow(after_read).to receive(:call)
    request_check(operation: "resume", from_check_id: partial.id)
    expect(response).to have_http_status(:accepted)
    expect(response.body).not_to include("fingerprints", "cursor_upper", "cursor_lower")
    expect(run_check(rule.checks.last)).to have_attributes(state: "completed", cursor_upper: [ 10 ], rows_processed: 3,
      violation_count: 5)
    request_check(operation: "resume", from_check_id: partial.id)
    expect(response.status).to eq(422)
  end

  it "rewinds and resets without pagination and isolates version history" do
    query[:pagination] = nil
    cursor["overlap"] = 0
    publish
    first = run_check
    expect(run_check).to have_attributes(rows_processed: 0, cursor_upper: [ 8 ])
    @db.execute("INSERT INTO accounts VALUES (12, 103)")
    expect(run_check.rows_processed).to eq(1)
    request_check(operation: "rewind", from_check_id: first.id)
    expect(run_check(rule.checks.last)).to have_attributes(cursor_lower: [ 8 ], rows_processed: 1)
    request_check(operation: "full_reset")
    expect(run_check(rule.checks.last)).to have_attributes(cursor_lower: nil, rows_processed: 5)
    publish
    request_check(operation: "rewind", from_check_id: first.id)
    expect(response.status).to eq(422)
    expect(run_check).to have_attributes(cursor_lower: nil, rows_processed: 5)
  end

  it "only adopts a lower maximum after the entire reset succeeds, including on explicit resume" do
    publish
    first = run_check
    @db.execute("DELETE FROM accounts WHERE id > 4")
    expect(run_check.state).to eq("failed")
    request_check(operation: "full_reset")
    allow(after_read).to receive(:call) do |fields|
      raise DataInvariants::Database::Rejected if fields == [ "id" ] && rule.checks.last.pages_completed == 1
    end
    partial = run_check(rule.checks.last)
    expect(partial).to have_attributes(state: "failed", pages_completed: 1, cursor_upper: [ 4 ])
    expect(partial.observations["cursor"]).to include("previous_check_id" => first.id)
    expect(run_check).to have_attributes(state: "failed", cursor_lower: [ 6 ])
    allow(after_read).to receive(:call)
    request_check(operation: "resume", from_check_id: partial.id)
    expect(response).to have_http_status(:accepted)
    reset = run_check(rule.checks.last)
    expect(reset).to have_attributes(state: "completed", cursor_upper: [ 4 ], rows_processed: 2)
    expect(reset.page_checkpoint.fetch("fingerprints").size).to eq(1)
    expect(run_check).to have_attributes(state: "completed", cursor_lower: [ 2 ], rows_processed: 1)
  end

  it "allows only a full reset to clear the watermark on an empty source" do
    publish
    run_check
    @db.execute("DELETE FROM accounts")
    expect(run_check.state).to eq("failed")
    request_check(operation: "full_reset")
    expect(run_check(rule.checks.last)).to have_attributes(state: "completed", cursor_upper: nil, rows_processed: 0)
    @db.execute("INSERT INTO accounts VALUES (1, 99)")
    expect(run_check).to have_attributes(state: "completed", cursor_lower: nil, rows_processed: 1)
  end

  it "rejects malformed strategies and cursor expressions before dispatch" do
    [
      cursor.merge("strategy" => "unknown"),
      cursor.merge("reconcile_interval_seconds" => 0),
      cursor.merge("reconcile_interval_seconds" => "60"),
      cursor.merge("columns" => %w[id id]),
      cursor.merge("columns" => [ "missing" ]),
      cursor.merge("overlap" => -1),
      cursor.merge("overlap" => "2"),
      cursor.merge("parameters" => [ "start" ]),
      cursor.merge("strategy" => "updated_at")
    ].each do |invalid|
      expect { DataInvariants::RuleDefinition.draft(rule, **query.merge(cursor: invalid)) }
        .to raise_error(DataInvariants::RuleDefinition::Invalid)
    end
    query[:pagination] = nil
    query[:sql] = "SELECT id + 1 AS id FROM accounts"
    expect { publish }.to raise_error(DataInvariants::RuleDefinition::Invalid)
  end

  it "keeps an empty source unbounded below and fails closed on a null cursor" do
    @db.execute("DELETE FROM accounts")
    publish
    expect(run_check).to have_attributes(state: "completed", cursor_upper: nil, rows_processed: 0)
    @db.execute("INSERT INTO accounts VALUES (2, 99)")
    expect(run_check).to have_attributes(cursor_lower: nil, rows_processed: 1)
    @db.execute("INSERT INTO accounts VALUES (NULL, 99)")
    expect(run_check.state).to eq("failed")
  end

  context "timestamp selection with independent identity pagination" do
    let(:engine) { "postgresql" }
    include_context "responsive PostgreSQL connection"
    let(:cursor) { { "strategy" => "updated_at", "columns" => %w[updated_at id], "overlap" => 1 } }

    before do
      query[:sql] = "SELECT id, updated_at FROM accounts"
      allow(client).to receive(:send_query)
      allow(client).to receive(:type_map_for_results=)
      allow(client).to receive(:set_single_row_mode)
      allow(client).to receive(:send_query_params) do |sql, params|
        values = params.map { |p| p[:type] == 1184 ? Time.iso8601(p[:value]).to_f : p[:value]&.to_i }
        result = execute(sql, values)
        allow(client).to receive(:get_result).and_return(result, nil)
      end
    end

    it "does not move the watermark back when the server clock regresses" do
      publish
      first = run_check
      allow(database).to receive(:observe).and_return("epoch" => "99")
      expect(run_check.state).to eq("failed")
      allow(database).to receive(:observe).and_return("epoch" => "101")
      expect(run_check.observations["cursor"]["previous_check_id"]).to eq(first.id)
    end

    it "can reset to a corrected database clock and resume with overlap" do
      publish
      run_check
      allow(database).to receive(:observe).and_return("epoch" => "99")
      request_check(operation: "full_reset")
      expect(run_check(rule.checks.last)).to have_attributes(state: "completed", server_time: Time.at(99))
      expect(run_check).to have_attributes(state: "completed", cursor_lower: [ "1970-01-01T00:01:38.000000Z", -(2**63) ])
    end

    it "uses the server clock, defers updates beyond it and includes late ties at the overlap edge" do
      publish
      first, original = run_with_fingerprints { @db.execute("UPDATE accounts SET updated_at = 101 WHERE id = 6") }
      expect(first).to have_attributes(state: "completed", rows_processed: 2, server_time: Time.at(100.125),
        cursor_upper: [ "1970-01-01T00:01:40.125000Z", 2**63 - 1 ])
      @db.execute("INSERT INTO accounts VALUES (0, 99.125)")
      allow(database).to receive(:observe).and_return("epoch" => "102")
      second, replay = run_with_fingerprints
      expect(second).to have_attributes(rows_processed: 3, cursor_lower: [ "1970-01-01T00:01:39.125000Z", -(2**63) ])
      expect(replay).to include(original.first)
    end
  end
end
