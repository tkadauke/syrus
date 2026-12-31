require "rails_helper"
require_relative "support/postgresql_commands"
require "pg"
require "mysql2"

RSpec.describe DataInvariants::Database do
  let_it_be(:user) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user) }
  let(:credential) do
    CredentialStore::Credential.create!(name: "Reports", credential_type: "data_invariants.postgresql",
      created_by: user, scope_type: "instance", safe_metadata: { host: "reports.example.org" },
      target_constraints: { allowed_hosts: [ "reports.example.org" ] }, allowed_tools: [ "data_invariants" ],
      payload: { database: "reports", username: "reader", password: "private-login" }.to_json)
  end
  let(:profile) do
    DatabaseProfile.create!(label: "Reports", engine: "postgresql", host: "reports.example.org", port: 5432,
      username: "reader", default_database: "reports", default_schema: "public", tls_mode: "verify_full",
      credential_store_credential_id: credential.id)
  end
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "postgresql", credential_id: credential.id, connection_id: profile.id) }
  let(:database) { target.database(context: context) }
  let(:bind) { described_class::Bind.new(type: :integer, value: 42) }
  let(:audits) { [] }

  before do
    %w[credential_store data_invariants].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    allow(Rails.logger).to receive(:info).and_wrap_original do |original, *args, &block|
      audits << JSON.parse(args.first) if args.first.to_s.start_with?('{"event":"data_invariants_query"')
      original.call(*args, &block)
    end
  end

  it "refuses unsafe reads before resolving a secret or opening either driver" do
    expect(CredentialStore::Broker).not_to receive(:with_credential_payload)
    expect(CredentialStore::Broker).not_to receive(:with_credential_env)
    expect(PG).not_to receive(:connect)
    expect(Mysql2::Client).not_to receive(:new)
    %w[mysql postgresql].each do |engine|
      adapter = DataInvariants::Target.new(adapter: engine, credential_id: credential.id).database(context: context)
      [
        "", "UPDATE t SET a=2", "WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x",
        "WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x", "SELECT 1; SELECT 2",
        "SELECT * FROM t FOR NO KEY UPDATE", "SELECT * FROM t FOR SHARE", "SELECT * FROM t LOCK IN SHARE MODE",
        "SELECT /*! INTO OUTFILE 'secret' */ 1", "SELECT /*M! secret */ 1", "SELECT /*+ SET_VAR(x=1) */ 1",
        "SELECT 1 INTO DUMPFILE 'secret'", "SELECT 1 INTO OUTFILE 'secret'", "SELECT @x := 1",
        "SELECT set_config('secret','x',false)", "SELECT pg_advisory_lock(1)", "SELECT GET_LOCK('secret', 1)",
        "SELECT pg_catalog.set_config('x','y',true)", "SELECT dangerous()", "SELECT \"dangerous\"()",
        "SET TRANSACTION READ WRITE", "SELECT 'unterminated", "SELECT ?", "SELECT 1 -- secret", "WITH x AS (SELECT 1) TABLE x", "SELECT (1"
      ].each do |sql|
        expect { adapter.each_row(sql) { } }.to raise_error(described_class::Rejected), sql
        expect { adapter.explain(sql) { } }.to raise_error(described_class::Rejected), sql
      end
    end
    expect(audits).not_to be_empty
    expect(audits.pluck("outcome").uniq).to eq([ "rejected" ])
    expect(audits.to_json).not_to include("secret")
  end

  it "checks types, timeout bounds and cursor order" do
    expect { described_class::Bind.new(type: :integer, value: "42") }.to raise_error(described_class::Rejected)
    expect { database.each_row("SELECT 1", timeout_ms: "1") { } }.to raise_error(described_class::Rejected)
    expect { database.each_row("SELECT 1", timeout_ms: 0) { } }.to raise_error(described_class::Rejected)
    expect(database.compare_cursor([ 1, 10 ], [ 1, 2 ])).to eq(1)
    expect(database.compare_cursor(1, 1)).to eq(0)
    expect { database.compare_cursor(1, "1") }.to raise_error(described_class::Rejected)
  end

  it "rejects text regardless of collation and validates even trailing cursor components" do
    %w[mysql postgresql].each do |engine|
      adapter = DataInvariants::Target.new(adapter: engine).database(context: context)
      expect { adapter.compare_cursor("A", "a") }.to raise_error(described_class::Rejected)
      expect { adapter.compare_cursor([ 1, "a" ], [ 2, "b" ]) }.to raise_error(described_class::Rejected)
      expect { adapter.compare_cursor([ 1, Float::NAN ], [ 2, 0.0 ]) }.to raise_error(described_class::Rejected)
    end
  end

  it "blocks non-admin and disabled access before leasing a credential" do
    expect(CredentialStore::Broker).not_to receive(:with_credential_payload)
    other = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: Factories.user(admin: false))
    expect { target.database(context: other).server_time }.to raise_error(described_class::Rejected)
    PluginRecord.find_by!(name: "data_invariants").update!(enabled: false)
    expect { database.server_time }.to raise_error(described_class::Rejected)
  end

  it "rejects credentials restricted to another host" do
    credential.update!(target_constraints: { allowed_hosts: [ "other.example.org" ] })
    expect(PG).not_to receive(:connect)
    expect { database.server_time }.to raise_error(described_class::Unavailable)
  end

  it "normalizes typed values and keeps SQL syntax inside binds opaque" do
    time = Time.new(2026, 1, 1, 12, 0, 0, "+02:00")
    expect(described_class::Bind.new(type: :timestamp, value: time).pg_param)
      .to eq(type: 1184, value: "2026-01-01T10:00:00.000000Z")
    expect(described_class::Bind.new(type: :boolean, value: false).pg_param).to eq(type: 16, value: "false")
    expect(described_class::Bind.new(type: :text, value: nil).pg_param).to eq(type: 25, value: nil)
    text = described_class::Bind.new(type: :text, value: "'; DELETE FROM t")
    expect(described_class::Statement.compile("SELECT ?", [ text ]) { "$1" }).to eq("SELECT $1")
  end

  def test_draft(cancelled: -> { false })
    DataInvariants::RuleTest.call(rule: target.rules.build(name: "Accounts"), context: context,
      adapter: target.adapter, sql: "SELECT id FROM accounts ORDER BY id", identity_columns: [ "id" ], cancelled: cancelled)
  end

  describe "PostgreSQL" do
    let(:client) { instance_double(PG::Connection) }
    include_context "responsive PostgreSQL connection"
    let(:result) { instance_double(PG::Result) }

    before do
      allow(client).to receive(:set_notice_processor)
      allow(client).to receive(:type_map_for_results=).with(instance_of(PG::TypeMapByOid))
    end

    { PG::SyntaxError => :invalid_sql, PG::UndefinedColumn => :invalid_schema,
      PG::UndefinedTable => :invalid_schema }.each do |error, status|
      it "reports #{error} during planning without disclosing diagnostics" do
        allow(PG).to receive(:connect).and_yield(client)
        allow(client).to receive(:send_query)
        expect(client).to receive(:send_query_params).with(/\AEXPLAIN /, [])
        expect(client).to receive(:set_single_row_mode)
        expect(client).to receive(:get_result).and_return(result)
        expect(result).to receive(:check).and_raise(error, "private diagnostic")
        expect(result).to receive(:clear)
        report = test_draft
        expect(report).to include(status: status, output: :unchecked)
        expect(report[:schema]).to eq(:invalid) if status == :invalid_schema
        expect([ report, audits ].to_json).not_to include("private")
      end
    end

    it "does not dispatch a read when cancelled as EXPLAIN finishes" do
      cancelled = false
      allow(PG).to receive(:connect).and_yield(client)
      allow(client).to receive(:send_query)
      expect(client).to receive(:send_query_params).with(/\AEXPLAIN /, [])
      expect(client).to receive(:set_single_row_mode)
      allow(client).to receive(:get_result).and_return(result, nil)
      allow(result).to receive(:check)
      expect(result).to receive(:each).and_yield({ "QUERY PLAN" => "Seq Scan on accounts (cost=1)" })
      expect(result).to receive(:clear) { cancelled = true }
      expect(test_draft(cancelled: -> { cancelled })).to include(status: :cancelled, rows: 0)
      expect(client).to have_received(:send_query).with("ROLLBACK")
    end

    it "orders real and double precision cursors using the installed PostgreSQL decoders" do
      allow(PG).to receive(:connect).and_yield(client)
      allow(client).to receive(:send_query)
      allow(client).to receive(:send_query_params)
      allow(client).to receive(:set_single_row_mode)
      allow(client).to receive(:get_result).and_return(nil)
      database.each_row("SELECT measurement FROM readings") { }

      expect(client).to have_received(:type_map_for_results=) do |map|
        decoders = map.coders.index_by(&:oid)
        [ 700, 701 ].each do |oid|
          decoder = decoders.fetch(oid)
          expect(database.compare_cursor(decoder.decode("10"), decoder.decode("2"))).to eq(1)
          expect(database.compare_cursor(decoder.decode("2.25"), decoder.decode("2.5"))).to eq(-1)
        end
      end
    end

    it "checks preview cancellation during a blocked write" do
      cancelled = false
      allow(PG).to receive(:connect).and_yield(client)
      allow(client).to receive(:send_query)
      allow(client).to receive(:flush).and_return(false)
      socket = double("socket")
      allow(client).to receive(:socket_io).and_return(socket)
      allow(socket).to receive(:wait_writable) do |seconds|
        expect(seconds).to be_positive.and(be <= DataInvariants::RuntimeBudget::POLL_INTERVAL)
        cancelled = true
        nil
      end
      expect(test_draft(cancelled: -> { cancelled })).to include(status: :cancelled, rows: 0)
    end

    %i[setup stream].each do |phase|
      it "closes a stalled PostgreSQL connection during #{phase} at the client deadline" do
        closed = false
        allow(PG).to receive(:connect) do |&block|
          block.call(client)
        ensure
          closed = true
        end
        stalled = phase == :setup
        allow(client).to receive(:send_query)
        allow(client).to receive(:send_query_params) { stalled = true }
        allow(client).to receive(:set_single_row_mode)
        time = 0.0
        allow(Process).to receive(:clock_gettime).and_call_original
        allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { time }
        allow(client).to receive(:block) do |seconds|
          time += seconds if stalled
          !stalled
        end
        expect { database.each_row("SELECT 1", timeout_ms: 600) { } }.to raise_error(DataInvariants::RuntimeBudget::Exhausted)
        expect(time).to be_within(0.001).of(0.6)
        expect(closed).to be(true)
        expect(client).not_to have_received(:send_query).with("ROLLBACK")
      end
    end

    it "clears a failed result and exits the connection block without sending further commands" do
      closed = false
      allow(PG).to receive(:connect) do |&block|
        block.call(client)
      ensure
        closed = true
      end
      expect(client).to receive(:send_query).with("BEGIN READ ONLY")
      expect(client).to receive(:send_query).with("SET LOCAL statement_timeout = 5000")
      expect(client).to receive(:send_query_params).with(/EXPLAIN SELECT/, [])
      expect(client).to receive(:set_single_row_mode)
      expect(client).to receive(:get_result).and_return(result)
      expect(result).to receive(:check).and_raise(PG::Error, "secret")
      expect(result).to receive(:clear)
      expect { database.explain("SELECT 1") { } }.to raise_error(described_class::Unavailable)
      expect(closed).to be(true)
      expect(audits.sole).to include("outcome" => "failed")
    end

    it "leases a restricted login, streams typed parameters and clears each result" do
      expect(PG).to receive(:connect).with(hash_including(host: "reports.example.org", password: "private-login",
        user: "reader", dbname: "reports", sslmode: "verify-full")).and_yield(client)
      expect(client).to receive(:send_query).with("BEGIN READ ONLY").ordered
      expect(client).to receive(:send_query).with("SET LOCAL statement_timeout = 750").ordered
      expect(client).to receive(:send_query_params).with("WITH x AS (SELECT $1 AS id) SELECT id, '?' FROM x",
        [ { type: 20, value: "42" } ]).ordered
      expect(client).to receive(:set_single_row_mode).ordered
      expect(client).to receive(:get_result).ordered.and_return(result)
      expect(result).to receive(:check).ordered
      expect(result).to receive(:each).ordered.and_yield({ "id" => "42" })
      expect(result).to receive(:clear).ordered
      expect(client).to receive(:get_result).ordered.and_return(nil)
      expect(client).to receive(:send_query).with("ROLLBACK").ordered
      rows = []
      database.each_row("WITH x AS (SELECT ? AS id) SELECT id, '?' FROM x", binds: [ bind ], timeout_ms: 750) { |row| rows << row }
      expect(rows).to eq([ { "id" => "42" } ])
      expect(audits.sole).to include("rows" => 1, "outcome" => "success", "target_id" => target.id)
    end

    it "reads raw aliases on both empty passes in one repeatable-read transaction" do
      allow(PG).to receive(:connect).and_yield(client)
      expect(client).to receive(:send_query).with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY").ordered
      expect(client).to receive(:send_query).with("SET LOCAL statement_timeout = 500").ordered
      expect(client).to receive(:send_query_params).with("SELECT id FROM accounts", []).twice
      expect(client).to receive(:set_single_row_mode).twice
      allow(client).to receive(:get_result).and_return(result, nil, result, nil)
      allow(result).to receive(:check)
      allow(result).to receive(:fields).and_return([ "id" ])
      allow(result).to receive(:each)
      expect(result).to receive(:clear).twice
      expect(client).to receive(:send_query).with("ROLLBACK").ordered

      columns = []
      source = database.verify("SELECT id FROM accounts", binds: [], timeout_ms: 500,
        on_columns: ->(fields, pass) { columns << [ fields, pass ] }) { raise "unexpected row" }
      expect(columns).to eq([ [ [ "id" ], 0 ], [ [ "id" ], 1 ] ])
      expect(database.source_current?(source)).to be(true)
      credential.update!(payload: { database: "other", username: "reader", password: "private-login" }.to_json)
      expect(database.source_current?(source)).to be(false)
    end

    it "checks cancellation after consuming the first read's final result" do
      cancelled = false
      allow(PG).to receive(:connect).and_yield(client)
      allow(client).to receive(:send_query)
      expect(client).to receive(:send_query_params).with(/\AEXPLAIN /, []).ordered
      expect(client).to receive(:send_query_params).with(/\ASELECT /, []).once.ordered
      expect(client).to receive(:set_single_row_mode).twice
      plan = instance_double(PG::Result, check: nil, clear: nil)
      allow(plan).to receive(:each).and_yield({ "QUERY PLAN" => "Seq Scan on accounts (cost=1)" })
      allow(client).to receive(:get_result).and_return(plan, nil, result, nil)
      allow(result).to receive_messages(check: nil, fields: [ "id" ])
      expect(result).to receive(:each).and_yield({ "id" => 1 })
      expect(result).to receive(:clear) { cancelled = true }
      expect(test_draft(cancelled: -> { cancelled })).to include(status: :cancelled, rows: 1)
      expect(audits.sole).to include("outcome" => "interrupted")
    end

    it "clears a timed-out draft result, closes the lease and never starts another pass" do
      rule = target.rules.create!(name: "Accounts", timeout_ms: 200)
      closed = false
      allow(PG).to receive(:connect) do |&block|
        block.call(client)
      ensure
        closed = true
      end
      plan = instance_double(PG::Result, check: nil)
      expect(plan).to receive(:each).and_yield({ "QUERY PLAN" => "Seq Scan on private (cost=2)" })
      expect(plan).to receive(:clear)
      expect(client).to receive(:send_query).with("BEGIN READ ONLY").ordered
      expect(client).to receive(:send_query).with("SET LOCAL statement_timeout = 200").ordered
      params = [ { type: 20, value: "42" } ]
      expect(client).to receive(:send_query_params).with("EXPLAIN SELECT $1 AS id", params).ordered
      expect(client).to receive(:send_query).with("ROLLBACK").ordered
      expect(client).to receive(:send_query).with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY").ordered
      expect(client).to receive(:send_query).with("SET LOCAL statement_timeout = 200").ordered
      expect(client).to receive(:send_query_params).with("SELECT $1 AS id", params).ordered
      expect(client).to receive(:set_single_row_mode).twice
      allow(client).to receive(:get_result).and_return(plan, nil, result)
      expect(result).to receive(:check).and_raise(PG::QueryCanceled, "private timeout")
      expect(result).to receive(:clear)

      report = DataInvariants::RuleTest.call(rule: rule, context: context, adapter: "postgresql",
        sql: "SELECT ? AS id", identity_columns: [ "id" ],
        parameters: [ { "name" => "key", "type" => "integer", "value" => 42 } ])
      expect(report[:status]).to eq(:interrupted)
      expect(report[:explain]).to include(full_scans: 1)
      expect(closed).to be(true)
      expect([ report, audits ].to_json).not_to include("private")
      expect(rule.reload.versions).to be_empty
    end

    it "checks revocation at execution time" do
      database
      credential.update!(revoked_at: Time.current)
      expect(PG).not_to receive(:connect)
      expect { database.schema { } }.to raise_error(described_class::Unavailable)
    end

    it "omits SQL, binds, credentials and driver diagnostics from failures and audits" do
      expect(PG).to receive(:connect).and_raise(PG::Error, "secret" * 1000)
      text = described_class::Bind.new(type: :text, value: "secret")
      expect { database.explain("SELECT ?, 'secret'", binds: [ text ]) { } }.to raise_error(described_class::Unavailable) do |error|
        expect(error.cause).to be_nil
      end
      expect(audits.sole).to include("operation" => "explain", "outcome" => "failed")
      expect(audits.to_json.bytesize).to be < 300
      expect(audits.to_json).not_to match(/private-login|secret|SELECT/)
    end
  end

  shared_context "MySQL target" do
    let(:connection) do
      Syrus::Host::MysqlConnection.new(label: "Reporting", host: "reports.example.org", port: 3306,
        username: "reader", default_database: "reports", allow_writes: true).tap(&:save!)
    end
    let(:credential) do
      MysqlDbBrowser::CredentialMaterial.store!(connection, "private-login", user: user).tap do |record|
        record.update!(allowed_surfaces: %w[admin api chat],
          allowed_tools: record.allowed_tools + %w[data_invariants database.scheduled_read])
      end
    end
    let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "mysql", credential_id: credential.id, connection_id: connection.id) }
  end

  describe "verified MySQL invariant reads" do
    include_context "MySQL target"

    [ nil, 1 ].each do |status|
      it "refuses to connect when the native TLS setter returns #{status.inspect}" do
        PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
        connection.update!(tls_mode: "verify_full")
        stub_const("Mysql2::Client::SSL_MODE_VERIFY_IDENTITY", 5)
        expect_any_instance_of(Mysql2::Client).to receive(:ssl_mode=).with(5).and_return(status)
        expect_any_instance_of(Mysql2::Client).not_to receive(:connect)

        expect { database.server_time }.to raise_error(described_class::Unavailable)
      end
    end
  end

  describe "publishing against a mutable MySQL connection" do
    include_context "MySQL target"
    let(:rule) { target.rules.create!(name: "Accounts") }
    let(:options) do
      { rule: rule, context: context, expected_number: 0, adapter: "mysql",
        sql: "SELECT id FROM accounts", identity_columns: [ "id" ] }
    end
    let(:result) { instance_double(Mysql2::Result, fields: [ "id" ]) }

    before do
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
      statement = instance_double(Mysql2::Statement, execute: result, close: nil)
      client = instance_double(Mysql2::Client, prepare: statement, query: nil, close: nil)
      allow(Mysql2::Client).to receive(:new).and_return(client)
      allow(result).to receive(:each).and_yield({ "id" => 1 })
    end

    it "uses only caller-scoped API credentials and the invariant grant for app tests" do
      operator = Factories.user(admin: false)
      app = DataInvariants::AppAccess.new(operator)
      target.action_grants.create!(user_id: operator.id, action: "test")
      args = options.except(:expected_number).merge(context: app.context)
      credential.update!(allowed_surfaces: [ "api" ])
      expect(DataInvariants::RuleTest.call(**args)[:status]).not_to eq(:ok)
      credential.update!(scope_id: operator.id, allowed_tools: [ "mysql_db_browser_admin" ])
      expect(DataInvariants::RuleTest.call(**args)[:status]).not_to eq(:ok)
      expect(Mysql2::Client).not_to have_received(:new)
      credential.update!(allowed_tools: [ "data_invariants" ])
      expect(DataInvariants::RuleTest.call(**args)[:status]).to eq(:ok)
      expect(Mysql2::Client).to have_received(:new).once
    end

    it "honors the MySQL agent access switch and the chat credential allowlist for bounded tests" do
      chat = ChatSession.create!(user: user)
      args = options.except(:expected_number).merge(context: McpToolContext.from_chat_session(chat))
      connection.update!(agentic_access_enabled: false)
      expect(DataInvariants::RuleTest.call(**args)[:status]).not_to eq(:ok)
      connection.update!(agentic_access_enabled: true)
      credential.update!(allowed_tools: [ "mysql_db_browser_admin" ])
      expect(DataInvariants::RuleTest.call(**args)[:status]).not_to eq(:ok)
      expect(Mysql2::Client).not_to have_received(:new)
      credential.update!(allowed_tools: [ "data_invariants" ])
      expect(DataInvariants::RuleTest.call(**args)[:status]).to eq(:ok)
      expect(Mysql2::Client).to have_received(:new).once
    end

    it "rejects admin activation when the publishing chat can no longer use MySQL" do
      chat = ChatSession.create!(user: user)
      connection.update!(agentic_access_enabled: true)
      version = DataInvariants::RuleVersions.publish!(**options.merge(context: McpToolContext.from_chat_session(chat)))
      activate = -> { DataInvariants::RuleActivation.new(rule, context).activate!(version_id: version.id, operation: "full_reset") }
      connection.update!(agentic_access_enabled: false)
      expect(&activate).to raise_error(DataInvariants::RuleActivation::Invalid)
      connection.update!(agentic_access_enabled: true)
      credential.update!(allowed_tools: [ "mysql_db_browser_admin" ])
      expect(&activate).to raise_error(DataInvariants::RuleActivation::Invalid)
      expect(rule.reload.state).to eq("draft")
      credential.update!(allowed_tools: %w[data_invariants database.scheduled_read])
      activate.call
      expect(rule.reload).to be_enabled
    end

    def activate
      version = DataInvariants::RuleVersions.publish!(**options)
      DataInvariants::RuleActivation.new(rule, context).activate!(version_id: version.id, operation: "full_reset")
      rule.reload
    end

    def scan_client
      statement = instance_double(Mysql2::Statement, execute: result, close: nil)
      client = instance_double(Mysql2::Client, prepare: statement, query: nil, close: nil)
      allow(client).to receive(:query).with(/SELECT UNIX_TIMESTAMP/).and_return([ { "epoch" => 123456 } ])
      client
    end

    it "runs with the browser disabled and leases the rotated password under the API grant" do
      activate
      check = DataInvariants::Scheduler.due!(rule)
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: false)
      credential.update!(payload: "rotated-password")
      client = scan_client
      expect(Mysql2::Client).to receive(:new).with(hash_including(password: "rotated-password")).and_return(client)
      DataInvariants::CheckJob.perform_now(check.id)
      expect(check.reload.outcome).to eq("violations")
      expect(client).to have_received(:query).with("START TRANSACTION READ ONLY")
      expect(client).to have_received(:close)
      lease = credential.access_events.where(action: "lease").last
      expect(lease).to have_attributes(surface: "api", tool_name: "database.scheduled_read", user_id: user.id)
      expect(lease.metadata).to include("profile_id" => connection.id, "target_id" => target.id, "operation" => "scan")
      expect(lease.metadata.to_json).not_to include("rotated-password", "SELECT")
    end

    it "never substitutes browser, agent or unrestricted grants for an explicit background grant" do
      connection.update!(agentic_access_enabled: true)
      activate
      [ %w[data_invariants mysql_db_browser_admin mysql_db_browser_execute_query], [] ].each do |tools|
        check = DataInvariants::Scheduler.manual!(rule, user:)
        credential.update!(allowed_tools: tools)
        expect { DataInvariants::CheckJob.perform_now(check.id) }.not_to change(credential.access_events.where(action: "lease"), :count)
        expect(check.reload).to have_attributes(outcome: "unknown", pages_completed: 0, cursor_upper: nil)
      end
    end

    it "discards a page when the profile changes during a read and leaves the original episode open" do
      activate
      clients = []
      allow(Mysql2::Client).to receive(:new) { scan_client.tap { |client| clients << client } }
      first = DataInvariants::Scheduler.manual!(rule, user:)
      DataInvariants::CheckJob.perform_now(first.id)
      episode = rule.violations.sole
      second = DataInvariants::Scheduler.manual!(rule, user:)
      allow(result).to receive(:each) do |&block|
        block.call("id" => 2)
        connection.update!(default_database: "other")
      end
      DataInvariants::CheckJob.perform_now(second.id)
      expect(second.reload).to have_attributes(outcome: "unknown", pages_completed: 0, page_checkpoint: nil)
      expect(second.occurrences).to be_empty
      expect(episode.reload.resolved_at).to be_nil
      expect(rule.violations.count).to eq(1)
      expect(rule.reload.pending_filing_check_id).to be_nil
      expect(clients).not_to be_empty
      clients.each { |client| expect(client).to have_received(:close) }
    end

    it "refuses queued reconciliation and deferred filing after deletion, even with an equivalent replacement" do
      activate
      queued = rule.checks.create!(target:, rule_version: rule.active_version, user_id: user.id,
        trigger_kind: "reconciliation", scheduled_at: Time.current)
      connection.dup.save!
      connection.destroy!
      expect(Mysql2::Client).not_to receive(:new)
      DataInvariants::CheckJob.perform_now(queued.id)
      expect(queued.reload).to have_attributes(outcome: "unknown", pages_completed: 0)
      # A refresh would release the closed Job's slot. A deleted source must leave it untouched.
      job = Factories.job_record(state: "closed")
      slot = DataInvariants::Filing.create!(target_id: target.id, rule_id: rule.id, job_id: job.id,
        group_key: "rule", requested_outcome: "investigate")
      expect { DataInvariants::JobFiling.new(rule, context).automatic }.not_to change(Job, :count)
      expect(slot.reload).to have_attributes(active_slot: 1, completed_at: nil)
    end

    it "checks the published version with its brokered login, clock and read-only snapshot" do
      version = DataInvariants::RuleVersions.publish!(**options)
      DataInvariants::RuleActivation.new(rule, context).activate!(version_id: version.id, operation: "full_reset")
      rule.reload
      statement = instance_double(Mysql2::Statement, execute: result, close: nil)
      client = instance_double(Mysql2::Client, prepare: statement, query: nil, close: nil)
      allow(Mysql2::Client).to receive(:new).and_return(client)
      allow(client).to receive(:query).with("SELECT UNIX_TIMESTAMP(CURRENT_TIMESTAMP(6)) AS epoch").and_return([ { "epoch" => 123456 } ])
      check = DataInvariants::Scheduler.due!(rule)
      DataInvariants::CheckJob.perform_now(check.id)
      expect(check.reload).to have_attributes(outcome: "violations", rule_version: version,
        pages_completed: 1, server_time: Time.at(123456), violation_count: 1)
      expect(client).to have_received(:query).with("START TRANSACTION READ ONLY")
      expect(client).to have_received(:query).with("ROLLBACK")
      expect(client).to have_received(:close)
    end

    it "uses the configured replica for publication and checks and retains only numeric replication metadata" do
      primary = CredentialStore::Credential.create!(name: "Primary", credential_type: "database",
        scope_type: "instance", created_by: user, payload: "private primary")
      primary_profile = connection.dup
      primary_profile.update!(credential_store_credential_id: primary.id)
      target.update!(credential_id: primary.id, connection_id: primary_profile.id,
        replica_credential_id: credential.id, replica_connection_id: connection.id)
      version = DataInvariants::RuleVersions.publish!(**options)
      expect(version.evaluation["credential_id"]).to eq(credential.id)
      DataInvariants::RuleActivation.new(rule, context).activate!(version_id: version.id, operation: "full_reset")

      statement = instance_double(Mysql2::Statement, execute: result, close: nil)
      client = instance_double(Mysql2::Client, prepare: statement, query: nil, close: nil)
      expect(Mysql2::Client).to receive(:new).with(hash_including(host: connection.host)).and_return(client)
      allow(client).to receive(:query).with(/SELECT UNIX_TIMESTAMP/).and_return([ { "epoch" => 123456 } ])
      allow(client).to receive(:query).with("SHOW REPLICA STATUS").and_return([
        { "Seconds_Behind_Source" => 4, "Exec_Source_Log_Pos" => 123, "Last_Error" => "private diagnostic" }
      ])
      check = DataInvariants::Scheduler.manual!(rule.reload, user: user)
      DataInvariants::CheckJob.perform_now(check.id)
      expect(check.reload.observations).to eq("available" => true, "replica" => true, "lag_seconds" => 4, "position" => "123")
      expect(check.runtime_usage).to include("statements" => 3)
      expect(audits.to_json).not_to include("private")
    end

    it "preserves identity through an equivalent explicit mapping and fences a changed endpoint" do
      original = DataInvariants::RuleVersions.publish!(**options)
      replacement = connection.dup
      replacement.save!
      target.update_columns(connection_id: nil)
      migration = DataInvariants::ProfileMigration.new(user:)
      migration.call(apply: true, mappings: { target.id => [ replacement.id ] })
      second = DataInvariants::RuleVersions.publish!(**options.merge(expected_number: 1))
      expect(second.evaluation["connection_id"]).to eq(replacement.id)
      expect(second.evaluation.values_at("source_fingerprint", "identity_generation"))
        .to eq(original.evaluation.values_at("source_fingerprint", "identity_generation"))
      target.update_columns(connection_id: nil)
      connection.destroy!
      replacement.update!(default_database: "another")
      expect(migration.call(apply: true).sole[:status]).to eq("reset_required")
      expect(target.reload.connection_id).to be_nil
      expect(migration.call(apply: true, mappings: { target.id => [ replacement.id ] }).sole[:reset_required]).to be(true)
      edit = options.merge(expected_number: 2)
      expect { DataInvariants::RuleVersions.publish!(**edit) }.to raise_error(DataInvariants::RuleVersions::ResetRequired)
      expect(DataInvariants::RuleVersions.reset_identity!(**edit).evaluation["identity_generation"]).to eq(3)
    end

    it "requires a reset when the same credential points at another database" do
      first = DataInvariants::RuleVersions.publish!(**options)
      connection.update!(default_database: "other")
      edit = options.merge(expected_number: 1)
      expect { DataInvariants::RuleVersions.publish!(**edit, confirm_same_identity: true) }
        .to raise_error(DataInvariants::RuleVersions::ResetRequired)
      second = DataInvariants::RuleVersions.reset_identity!(**edit)
      expect(second.evaluation["identity_generation"]).to eq(2)
      expect(second.evaluation["source_fingerprint"]).not_to eq(first.reload.evaluation["source_fingerprint"])
      expect(second.evaluation.to_json).not_to match(/reports.example.org|other|private-login|reader/)
    end

    it "discards a sample when the database changes during verification" do
      allow(result).to receive(:each) { connection.update!(default_database: "other") }
      expect { DataInvariants::RuleVersions.publish!(**options) }.to raise_error(DataInvariants::RuleVersions::Stale)
      expect(rule.reload.current_version).to be_nil
    end
  end

  describe "MySQL draft tests" do
    include_context "MySQL target"

    { 1064 => :invalid_sql, 1054 => :invalid_schema, 1146 => :invalid_schema }.each do |number, status|
      it "reports MySQL error #{number} during planning without disclosing diagnostics" do
        PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
        client = instance_double(Mysql2::Client, query: nil)
        allow(Mysql2::Client).to receive(:new).and_return(client)
        expect(client).to receive(:prepare).with(/\AEXPLAIN /)
          .and_raise(Mysql2::Error.new("private diagnostic", nil, number))
        expect(client).to receive(:close)
        report = test_draft
        expect(report).to include(status: status, output: :unchecked)
        expect(report[:schema]).to eq(:invalid) if status == :invalid_schema
        expect(client).to have_received(:query).with("ROLLBACK")
        expect([ report, audits ].to_json).not_to include("private")
      end
    end

    it "does not execute a second pass when cancelled as the first pass finishes" do
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
      client = instance_double(Mysql2::Client, query: nil)
      allow(Mysql2::Client).to receive(:new).and_return(client)
      plan = instance_double(Mysql2::Statement, execute: [ { "type" => "ref", "key" => "id" } ], close: nil)
      statement = instance_double(Mysql2::Statement)
      expect(client).to receive(:prepare).twice.and_return(plan, statement)
      rows = instance_double(Mysql2::Result, fields: [ "id" ])
      expect(statement).to receive(:execute).once.and_return(rows)
      cancelled = false
      expect(rows).to receive(:each) do |&block|
        block.call({ "id" => 1 })
        cancelled = true
      end
      expect(statement).to receive(:close)
      expect(client).to receive(:close)
      expect(test_draft(cancelled: -> { cancelled })).to include(status: :cancelled, rows: 1)
      expect(client).to have_received(:query).with("ROLLBACK").twice
    end

    it "closes both statements, rolls back and releases the connection on mid-stream cancellation" do
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
      rule = target.rules.create!(name: "Accounts")
      client = instance_double(Mysql2::Client, query: nil)
      expect(Mysql2::Client).to receive(:new).with(hash_including(read_timeout: 5)).and_return(client)
      sql = "SELECT id FROM accounts ORDER BY id"
      plan = instance_double(Mysql2::Statement, execute: [ { "type" => "ref", "key" => "private" } ])
      rows = instance_double(Mysql2::Result, fields: [ "id" ])
      statement = instance_double(Mysql2::Statement, execute: rows)
      expect(client).to receive(:prepare).with("EXPLAIN #{sql}").ordered.and_return(plan)
      expect(plan).to receive(:close).ordered
      expect(client).to receive(:prepare).with(sql).ordered.and_return(statement)
      cancelled = false
      expect(rows).to receive(:each) do |&block|
        block.call({ "id" => 1 })
        cancelled = true
        block.call({ "id" => 2 })
        raise "stream should have stopped"
      end
      expect(statement).to receive(:close).ordered
      expect(client).to receive(:close).ordered
      report = DataInvariants::RuleTest.call(rule: rule, context: context, adapter: "mysql",
        sql: sql, identity_columns: [ "id" ], cancelled: -> { cancelled })
      expect(report).to include(status: :cancelled, rows: 1)
      expect(client).to have_received(:query).with("ROLLBACK").twice
      expect(audits.sole).to include("outcome" => "interrupted")
      expect(rule.reload.versions).to be_empty
    end
  end

  describe "MySQL" do
    include_context "MySQL target"
    let(:client) { instance_double(Mysql2::Client) }
    let(:verifying) { false }
    let(:statement) { instance_double(Mysql2::Statement) }

    before do
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
      expect(Mysql2::Client).to receive(:new).with(hash_including(password: "private-login", database: "reports",
        reconnect: false, local_infile: false)).and_return(client)
      expect(client).to receive(:query).with("SET SESSION max_execution_time = 5000").ordered
      expect(client).to receive(:query).with("SET SESSION time_zone = '+00:00'").ordered
      expect(client).to receive(:query).with("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ").ordered if verifying
      expect(client).to receive(:query).with("START TRANSACTION READ ONLY").ordered
    end

    after do
      expect(statement).to have_received(:close)
      expect(client).to have_received(:close)
    end

    def prepare(sql, *params, rows:, stream: true)
      allow(client).to receive(:close)
      expect(client).to receive(:query).with("ROLLBACK")
      allow(statement).to receive(:close)
      expect(client).to receive(:prepare).with(sql).ordered.and_return(statement)
      expect(statement).to receive(:execute).with(*params, hash_including(stream: stream, cache_rows: !stream)).and_return(rows)
    end

    it "uses a read-only transaction even on a write-enabled connection and closes on early exit" do
      prepare("EXPLAIN SELECT ?", 42, stream: false, rows: [ { "plan" => "private" }, {} ])
      database.explain("SELECT ?", binds: [ bind ]) { break }
      expect(audits.sole).to include("rows" => 1, "outcome" => "interrupted")
    end

    context "when validating a version" do
      let(:verifying) { true }

      it "publishes through both streaming passes with the declared evidence and composite identity" do
        sql = "SELECT tenant, id, note FROM accounts"
        result = instance_double(Mysql2::Result, fields: %w[tenant id note])
        allow(result).to receive(:each).and_yield({ "tenant" => 1, "id" => 2, "note" => nil })
          .and_yield({ "tenant" => 2, "id" => 2, "note" => "private" })
        allow(client).to receive(:close)
        expect(client).to receive(:query).with("ROLLBACK")
        allow(statement).to receive(:close)
        expect(client).to receive(:prepare).with(sql).and_return(statement)
        expect(statement).to receive(:execute).with(hash_including(stream: true)).twice.and_return(result)
        rule = target.rules.create!(name: "Accounts")
        version = DataInvariants::RuleVersions.publish!(rule: rule, context: context, expected_number: 0,
          sql: sql, adapter: "mysql", identity_columns: %w[tenant id], settings: { evidence_columns: [ "note" ] })
        expect(version.reload.sql).to eq(sql)
        expect(audits.sole).to include("rows" => 4, "operation" => "verify")
      end
    end

    it "inspects columns in the configured database" do
      prepare(/information_schema.columns WHERE table_schema = DATABASE\(\)/, rows: [ { "column_name" => "id" } ])
      expect { |block| database.schema(&block) }.to yield_with_args({ "column_name" => "id" })
    end

    it "uses the database clock" do
      prepare("SELECT UNIX_TIMESTAMP(CURRENT_TIMESTAMP(6)) AS epoch", rows: [ { "epoch" => 123 } ])
      expect(database.server_time).to eq(Time.at(123).utc)
      expect(credential.access_events.order(:id).pluck(:action)).to eq(%w[lease revoke])
    end
  end
end
