require "rails_helper"
require "sqlite3"
require "pg"
require "mysql2"

RSpec.describe DataInvariants::Keyset do
  let(:admin) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: admin) }
  let(:credential) do
    CredentialStore::Credential.create!(name: "Reports", credential_type: "database",
      scope_type: "instance", created_by: admin, payload: "private connection")
  end
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: engine, credential_id: credential.id) }
  let(:rule) { target.rules.create!(name: "Accounts", max_rows: 5) }
  let(:database) { target.database(context: context) }
  let(:source) { DataInvariants::Database::Source.new("reports", 1) }
  let(:columns) { %w[tenant id] }
  let(:pagination) { { "columns" => columns, "page_size" => 2 } }
  let(:query) do
    { adapter: engine, sql: "SELECT tenant, id FROM accounts", identity_columns: columns, pagination: pagination }
  end
  let(:check) { DataInvariants::Scheduler.manual!(rule, user: admin) }
  let(:client) { double("client") }
  let(:calls) { [] }
  let(:on_row) { ->(_) {} }

  # The suite has no external servers. Forward both drivers' actual statements
  # and parameters to a WAL database so a second writer can commit mid-scan.
  around do |example|
    Dir.mktmpdir do |dir|
      path = File.join(dir, "reports.sqlite3")
      @reader = SQLite3::Database.new(path)
      @writer = SQLite3::Database.new(path)
      @writer.execute_batch(<<~SQL)
        PRAGMA journal_mode=WAL;
        CREATE TABLE accounts (tenant INTEGER, id INTEGER);
        INSERT INTO accounts VALUES (2, 1), (1, 8), (1, 2), (1, 6);
      SQL
      example.run
    ensure
      @reader.close
      @writer.close
    end
  end

  def result_for(sql, values)
    calls << [ sql, values ]
    rows = @reader.execute(sql, values).map { |row| columns.zip(row).to_h }
    result = double("result", fields: columns, check: true, clear: nil)
    allow(result).to receive(:each) do |&block|
      rows.each do |row|
        block.call(row)
        on_row.call(row)
      end
    end
    result
  end

  def publish!
    DataInvariants::RuleVersions.publish!(rule: rule, context: context, expected_number: 0, **query)
    rule.update!(enabled: true)
    calls.clear
  end

  def run_check
    DataInvariants::CheckJob.perform_now(check.id)
    check.reload
  end

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    allow(DataInvariants::Database).to receive(:for).and_return(database)
    allow(database).to receive(:source_current?).with(source).and_return(true)
    allow(database).to receive(:with_client) do |_, &block|
      @reader.transaction { block.call(client, source) }
    end
    allow(database).to receive(:observe).and_return("epoch" => "123456")
  end

  shared_examples "a keyset scan" do
    it "binds the whole tuple and lookahead limit, ignoring inserts on both sides in the same snapshot" do
      publish!
      allow(on_row).to receive(:call) do
        if calls.size == 1 && @writer.get_first_value("SELECT COUNT(*) FROM accounts") == 4
          @writer.execute("INSERT INTO accounts VALUES (1, 1), (3, 1)")
        end
      end
      expect(run_check).to have_attributes(outcome: "violations", pages_completed: 2, rows_processed: 4,
        page_checkpoint: { "key" => [ 2, 1 ] }, cursor_upper: nil)
      expect(calls.map(&:last)).to eq([ [ 1, nil, nil, 3 ], [ 0, 1, 6, 3 ] ])
      expect(calls.first.first).to include("(page_rows.tenant, page_rows.id) > (#{markers})", "LIMIT #{limit}")
      expect(@writer.get_first_value("SELECT COUNT(*) FROM accounts")).to eq(6)
    end

    it "rejects a null trailing component and duplicate tuples spanning the page boundary" do
      publish!
      @writer.execute("INSERT INTO accounts VALUES (1, 6)")
      expect(run_check).to have_attributes(state: "failed", pages_completed: 0, page_checkpoint: nil)
      @writer.execute("INSERT INTO accounts VALUES (1, NULL)")
      expect { DataInvariants::RuleSample.verify!(DataInvariants::RuleDefinition.draft(rule, **query), database) }
        .to raise_error(DataInvariants::RuleSample::Invalid)
    end

    it "keeps the previous checkpoint when cancelled mid-page" do
      publish!
      allow(on_row).to receive(:call) { check.cancel! if calls.size == 2 }
      expect(run_check).to have_attributes(state: "cancelled", pages_completed: 1, rows_processed: 2,
        page_checkpoint: { "key" => [ 1, 6 ] }, outcome: "unknown")
      expect { run_check }.not_to change(calls, :size)
    end

    it "reopens after the committed key and discards partial work on a driver interruption" do
      publish!
      allow(on_row).to receive(:call) { raise interruption if calls.size == 2 }
      check
      expect { run_check }.to have_enqueued_job(DataInvariants::CheckJob).with(check.id)
      expect(check).to have_attributes(state: "queued", pages_completed: 1, rows_processed: 2, outcome: "unknown")
      @writer.execute("INSERT INTO accounts VALUES (1, 1), (1, 7)")
      expect(run_check).to have_attributes(state: "completed", pages_completed: 3, violation_count: 5,
        rows_processed: 5, bytes_processed: 5 * { "tenant" => 1, "id" => 1 }.to_json.bytesize)
      expect(calls.map { |_, values| values[1, 2] }).to eq([ [ nil, nil ], [ 1, 6 ], [ 1, 6 ], [ 1, 8 ] ])
    end
  end

  context "MySQL" do
    let(:engine) { "mysql" }
    let(:markers) { "?, ?" }
    let(:limit) { "?" }
    let(:interruption) { Mysql2::Error.new("lost connection") }

    before do
      allow(client).to receive(:query)
      allow(client).to receive(:prepare) do |sql|
        statement = double("statement", close: nil)
        allow(statement).to receive(:execute) { |*values, **| result_for(sql, values) }
        statement
      end
    end

    include_examples "a keyset scan"
  end

  context "PostgreSQL" do
    let(:engine) { "postgresql" }
    let(:markers) { "$2, $3" }
    let(:limit) { "$4" }
    let(:interruption) { PG::QueryCanceled.new("timeout") }

    before do
      allow(client).to receive(:exec)
      allow(client).to receive(:type_map_for_results=)
      allow(client).to receive(:set_single_row_mode)
      allow(client).to receive(:send_query_params) do |sql, params|
        result = result_for(sql, params.map { |param| param.fetch(:value)&.to_i })
        allow(client).to receive(:get_result).and_return(result, nil)
      end
    end

    include_examples "a keyset scan"

    it "recovers an abandoned page once and fences late writes by the expired worker" do
      publish!
      worker = DataInvariants::Check.find(check.id)
      worker.start!
      worker.update!(page_checkpoint: { "key" => [ 1, 6 ] }, rows_processed: 2, violation_count: 2,
        pages_completed: 1, updated_at: 16.minutes.ago)
      DataInvariants::Callbacks.on_tick
      expect(check.reload.state).to eq("queued")
      allow(on_row).to receive(:call) { worker.stop!("failed", "interrupted") }
      expect(run_check).to have_attributes(state: "completed", rows_processed: 4, pages_completed: 2)
      expect(calls.sole.last).to eq([ 0, 1, 6, 3 ])
    end

    it "does not splice a second snapshot into a snapshot-required check" do
      query[:consistency] = "snapshot"
      publish!
      allow(on_row).to receive(:call) { raise interruption if calls.size == 2 }
      expect(run_check).to have_attributes(state: "failed", outcome: "unknown", pages_completed: 1)
    end

    it "preserves total budgets on restart and never commits part of an over-budget page" do
      rule.update!(max_rows: 3)
      publish!
      allow(on_row).to receive(:call) { raise interruption if calls.size == 2 }
      expect(run_check.state).to eq("queued")
      expect(run_check).to have_attributes(state: "failed", failure: { "code" => "limit_exceeded" },
        pages_completed: 1, rows_processed: 2, violation_count: 2)
    end

    it "rejects offset syntax, unstable expressions, incomplete keys and invalid page sizes before dispatch" do
      [
        { pagination: { "offset" => "start", "limit" => "size" } },
        { pagination: pagination.merge("columns" => [ "tenant" ]) },
        { pagination: pagination.merge("columns" => [ "tenant", "id DESC" ]) },
        { pagination: pagination.merge("page_size" => 0) },
        { pagination: pagination.merge("page_size" => 6) },
        { sql: "SELECT tenant, row_number() OVER () AS id FROM accounts" },
        { sql: "SELECT tenant, id + 1 AS id FROM accounts" },
        { sql: query[:sql] + " ORDER BY id DESC" },
        { sql: query[:sql] + " LIMIT 1 OFFSET 0", pagination: nil },
        { sql: query[:sql] + " LIMIT 0, 1", pagination: nil }
      ].each do |changes|
        expect { DataInvariants::RuleDefinition.draft(rule, **query.merge(changes)) }
          .to raise_error(DataInvariants::RuleDefinition::Invalid)
      end
    end
  end
end
