require "rails_helper"
require_relative "../../support/mysql_diagnostics"

RSpec.describe AdminMysql::Inspector do
  include MysqlDiagnostics
  it "reports unavailable when the Rails adapter is not mysql2" do
    expect(described_class.mysql?).to be(false)

    expect {
      described_class.new.snapshot
    }.to raise_error(described_class::Unavailable)
  end

  let(:inspector) { described_class.new }

  it "normalizes missing Performance Schema permissions into actionable hints" do
    stub_mysql
    allow(mysql_connection).to receive(:exec_query).with(include("events_statements_summary_by_digest"))
      .and_raise(StandardError, "Mysql2::Error: SELECT command denied to user 'syrus' for table 'events_statements_summary_by_digest'")

    payload = inspector.snapshot(sections: %w[diagnostics]).fetch(:statement_digests).fetch(:error)

    expect(payload).to include(
      message: "The Syrus MySQL user cannot read Performance Schema statement digests.",
      hint: include("Grant SELECT")
    )
    expect(payload.fetch(:setup_sql)).to include(include("performance_schema.events_statements_summary_by_digest"))
  end

  describe "storage and DDL progress" do
    it "reports progress and remaining time for a running index build" do
      stub_mysql(processes: [ { "Id" => 17413, "Time" => 300, "Info" => "CREATE INDEX idx ON test_insight_cases (a)" } ])
      allow(mysql_connection).to receive(:exec_query).with(include("setup_instruments"))
        .and_return([ { "NAME" => "stage/innodb/alter table (read PK and internal sort)", "ENABLED" => "YES" } ])
      allow(mysql_connection).to receive(:exec_query).with(include("setup_consumers"))
        .and_return([ { "NAME" => "events_stages_current", "ENABLED" => "YES" } ])
      allow(mysql_connection).to receive(:exec_query).with(include("performance_schema.events_stages_current")).and_return([
        { "PROCESSLIST_ID" => 17413, "EVENT_NAME" => "stage/innodb/alter table (read PK and internal sort)",
          "WORK_COMPLETED" => 250, "WORK_ESTIMATED" => 1000 }
      ])

      progress = inspector.snapshot(sections: %w[live]).fetch(:ddl_progress)

      expect(progress[:available]).to be(true)
      expect(progress[:rows].first).to include(
        thread_id: 17413, percent_complete: 25.0, elapsed_seconds: 300,
        estimated_remaining_seconds: 900, statement: include("CREATE INDEX")
      )
    end

    it "says how to enable progress instead of reporting no DDL when the instruments are off" do
      stub_mysql
      allow(mysql_connection).to receive(:exec_query).with(include("setup_instruments"))
        .and_return([ { "NAME" => "stage/innodb/alter table (read PK and internal sort)", "ENABLED" => "NO" } ])
      allow(mysql_connection).to receive(:exec_query).with(include("setup_consumers"))
        .and_return([ { "NAME" => "events_stages_current", "ENABLED" => "NO" } ])

      progress = inspector.snapshot(sections: %w[live]).fetch(:ddl_progress)

      expect(progress[:available]).to be(false)
      expect(progress[:error][:message]).to include("events_stages_current")
      expect(progress[:error][:setup_sql]).to include(include("setup_instruments"), include("setup_consumers"))
    end

    it "lists the largest tables with data and index sizes" do
      stub_mysql
      allow(mysql_connection).to receive(:exec_query).with(include("information_schema.TABLES")).and_return([
        { "TABLE_NAME" => "test_insight_cases", "ENGINE" => "InnoDB", "TABLE_ROWS" => 42_000_000,
          "DATA_LENGTH" => 9_000, "INDEX_LENGTH" => 1_000, "DATA_FREE" => 5 }
      ])

      storage = inspector.snapshot(sections: %w[storage], limit: 10).fetch(:storage)

      expect(storage).to include(available: true, approximate: true)
      expect(storage[:tables].first).to eq(
        table: "test_insight_cases", engine: "InnoDB", estimated_rows: 42_000_000,
        data_bytes: 9_000, index_bytes: 1_000, total_bytes: 10_000, free_bytes: 5
      )
      expect(mysql_connection).to have_received(:exec_query).with(include("TABLE_SCHEMA = 'syrus_production'"))
    end
  end

  it "builds the process list from SHOW FULL PROCESSLIST without aggregating information_schema" do
    stub_mysql(processes: [
      { "Id" => 7, "User" => "syrus", "Host" => "web", "db" => "syrus", "Command" => "Sleep", "Time" => 900, "State" => nil, "Info" => nil },
      { "Id" => 4, "User" => "syrus", "Host" => "worker", "db" => "syrus", "Command" => "Query", "Time" => 10, "State" => "executing", "Info" => "SELECT 1" },
      { "Id" => 5, "User" => "syrus", "Host" => "worker", "db" => "syrus", "Command" => "Query", "Time" => 30, "State" => "executing", "Info" => "SELECT 2" }
    ])

    rows = inspector.snapshot(sections: %w[live], limit: 2).fetch(:process_list)

    expect(rows.map { |row| row[:id] }).to eq([ 5, 4 ])
    expect(rows.first).to include(command: "Query", info: "SELECT ?")
    expect(rows).to all(satisfy { |row| !row.key?(:statement_verifier) })
    expect(mysql_connection).not_to have_received(:exec_query).with(include("information_schema.PROCESSLIST"))
  end

  it "reports sleeping connections when idle process rows are omitted" do
    stub_mysql(processes: [ { "Id" => 10, "Command" => "Sleep" } ])
    allow(mysql_connection).to receive(:exec_query).with(/SHOW GLOBAL STATUS/).and_return([
      { "Variable_name" => "Threads_connected", "Value" => "10" },
      { "Variable_name" => "Threads_running", "Value" => "2" }
    ])

    payload = inspector.snapshot(sections: [ "live" ])

    expect(payload.fetch(:process_list)).to be_empty
    expect(payload.fetch(:connection_summary)).to include(
      threads_connected: 10,
      threads_running: 2,
      sleeping_connections: 8
    )
  end

  it "redacts literals from process-list and slow-log SQL" do
    sql = "SELECT * FROM users WHERE email = 'person@example.com' AND attempts = 12 AND token = 0xdeadbeef"

    stub_mysql(processes: [ { "Id" => 1, "Info" => sql } ])
    allow(Syrus::Host::PerformanceLogging).to receive(:recent_slow_sql).and_return([ { "sql" => sql } ])
    snapshot = inspector.snapshot(sections: %w[live diagnostics])
    expect(snapshot.dig(:slow_sql_events, :rows, 0, :sql)).to eq(snapshot.dig(:process_list, 0, :info))
    expect(snapshot.dig(:process_list, 0, :info)).to eq(
      "SELECT * FROM users WHERE email = ? AND attempts = ? AND token = ?"
    )
  end

  it "redacts literals when looking up one process for a pending kill action" do
    stub_mysql(processes: [
      { "Id" => 42, "User" => "syrus", "Host" => "worker", "db" => "syrus", "Command" => "Query", "Time" => 3,
        "State" => "executing", "Info" => "SELECT * FROM users WHERE token = 'top-secret'" }
    ])

    process = inspector.process(42)
    expect(process).to include(
      id: 42,
      info: "SELECT * FROM users WHERE token = ?",
      statement_verifier: match(/\A[0-9a-f]{64}\z/)
    )
    expect(process[:statement_verifier]).not_to eq(Digest::SHA256.hexdigest("SELECT * FROM users WHERE token = 'top-secret'"))
  end

  it "redacts string literals truncated by the diagnostic limit" do
    stub_mysql(processes: [ { "Id" => 1, "Info" => "SELECT '#{"sensitive" * 200}'" } ])
    redacted = inspector.process(1).fetch(:info)

    expect(redacted).to eq("SELECT ?")
  end

  it "parses string thread ids as decimal and rejects non-decimal forms" do
    stub_mysql
    expect(inspector.kill_query("010")).to include(killed: true, thread_id: 10)
    expect(mysql_connection).to have_received(:execute).with("KILL QUERY 10")
    expect { inspector.kill_query("0x10") }.to raise_error(ArgumentError)
    expect(mysql_connection).to have_received(:execute).with(/\AKILL /).once
  end

  it "revalidates the captured statement before killing a query" do
    stub_mysql(processes: [
      { "Id" => 42, "User" => "syrus", "Host" => "worker", "db" => "syrus", "Command" => "Query", "Time" => 1, "State" => "executing", "Info" => "UPDATE jobs SET state = 'running'" }
    ])

    expect {
      inspector.kill_query(42, expected_statement: "SELECT * FROM jobs")
    }.to raise_error(ArgumentError)
    expect(mysql_connection).not_to have_received(:execute).with(/\AKILL /)
  end

  it "uses a keyed verifier to detect changes between statements with identical redaction" do
    row = { "Id" => 42, "Info" => "UPDATE jobs SET state = 'running'" }
    stub_mysql(processes: [ row ])
    captured = inspector.process(42)
    row["Info"] = "UPDATE jobs SET state = 'failed'"
    expect(inspector.process(42).fetch(:info)).to eq(captured.fetch(:info))

    expect {
      inspector.kill_query(
        42,
        expected_statement: "UPDATE jobs SET state = ?",
        expected_statement_verifier: captured.fetch(:statement_verifier)
      )
    }.to raise_error(ArgumentError)
    expect(mysql_connection).not_to have_received(:execute).with(/\AKILL /)
  end

  it "adds a per-statement timeout hint to expensive diagnostic SELECTs" do
    stub_const("AdminMysql::Inspector::DIAGNOSTIC_SELECT_TIMEOUT_MS", 750)
    stub_mysql
    inspector.snapshot(sections: %w[storage diagnostics])

    %w[information_schema.TABLES events_statements_summary_by_digest].each do |table|
      expect(mysql_connection).to have_received(:exec_query).with(
        a_string_including("SELECT /*+ MAX_EXECUTION_TIME(750) */", table)
      )
    end
  end

  it "bounds the statement digest read and reports aggregate timing" do
    stub_mysql
    allow(mysql_connection).to receive(:exec_query).with(include("events_statements_summary_by_digest")).and_return([
      { "SCHEMA_NAME" => "syrus_production", "DIGEST_TEXT" => "SELECT * FROM jobs WHERE id = ?", "COUNT_STAR" => 3,
        "total_seconds" => "1.5", "avg_seconds" => "0.5", "max_seconds" => "0.8", "SUM_ROWS_SENT" => 3,
        "SUM_ROWS_EXAMINED" => 30, "FIRST_SEEN" => nil, "LAST_SEEN" => nil }
    ])

    payload = inspector.snapshot(sections: %w[diagnostics], limit: 5).fetch(:statement_digests)

    expect(payload).to include(available: true)
    expect(payload.fetch(:rows).first).to include(count: 3, total_seconds: 1.5, avg_seconds: 0.5, rows_examined: 30)
    expect(mysql_connection).to have_received(:exec_query).with(include("MAX_EXECUTION_TIME", "events_statements_summary_by_digest"))
  end

  it "returns recent Syrus slow-SQL events with calling context" do
    stub_mysql
    allow(Syrus::Host::PerformanceLogging).to receive(:recent_slow_sql).and_call_original
    allow(Syrus::Host::PerformanceLogging).to receive(:recent_slow_sql).with(limit: 5).and_return([
      { "occurred_at" => "2026-11-28T10:00:00Z", "duration_ms" => 420.5,
        "sql" => "SELECT * FROM jobs WHERE id = 42", "controller" => "Api::JobsController", "action" => "show" }
    ])

    payload = inspector.snapshot(sections: %w[diagnostics], limit: 5).fetch(:slow_sql_events)

    expect(payload).to include(available: true)
    expect(payload.fetch(:rows).first).to include(
      duration_ms: 420.5, sql: "SELECT * FROM jobs WHERE id = ?", controller: "Api::JobsController", action: "show"
    )
  end

  it "degrades recent slow-SQL event failures to an unavailable section" do
    stub_mysql
    allow(Syrus::Host::PerformanceLogging).to receive(:recent_slow_sql).and_raise("event store unavailable")

    expect(inspector.snapshot(sections: %w[diagnostics], limit: 5).fetch(:slow_sql_events)).to include(
      available: false, rows: [], error: include(message: "event store unavailable")
    )
  end
end
