require "rails_helper"
require "pg"

RSpec.describe CredentialStore::DatabaseConnections do
  let_it_be(:user) { Factories.user(admin: true) }
  let(:context) { McpToolContext.new(surface: :admin, role: nil, user:) }
  let_it_be(:credential) do
    CredentialStore::Credential.create!(name: "reporting", created_by: user, scope_type: "user", scope_id: user.id,
      credential_type: "credential_store.postgresql_connection", payload: "first-password",
      allowed_surfaces: %w[admin api chat], allowed_tools: %w[postgresql.admin postgresql.read],
      target_constraints: { "allowed_hosts" => [ "db.example.org" ] })
  end
  let_it_be(:profile) do
    DatabaseProfile.create!(label: "Warehouse", engine: "postgresql", host: "db.example.org", port: 5432,
      username: "reader", default_database: "warehouse", default_schema: 'my"schema', search_path: %w[public],
      tls_mode: "verify_full", credential_store_credential_id: credential.id)
  end
  let(:service) { connections("postgresql.admin") }
  let(:client) { postgres_client }

  def connections(consumer, caller_context = context)
    Syrus::Host::DatabaseProfiles.connections(context: caller_context, consumer:)
  end

  def postgres_client
    client = instance_double(PG::Connection, finish: nil)
    allow(client).to receive(:quote_ident) { |name| PG::Connection.quote_ident(name) }
    allow(client).to receive(:exec_params).and_return([])
    allow(client).to receive(:exec).and_return(double(getvalue: 'my"schema'))
    client
  end

  it "tests without the browser, verifies TLS, binds the quoted schema path and releases each fresh lease" do
    expect(service.list.map(&:id)).to eq([ profile.id ])
    expect(service.find(profile.id).to_h.keys).not_to include(:username, :host, :credential_store_credential_id)
    %w[first-password rotated-password].each do |password|
      connection = postgres_client
      expect(PG).to receive(:connect).with(hash_including(host: profile.host, dbname: "warehouse",
        password:, sslmode: "verify-full", connect_timeout: 5, options: /statement_timeout/)).and_return(connection)
      expect(service.test(profile.id)).to eq(success: true)
      expect(connection).to have_received(:exec_params).with(/set_config/, [ '"my""schema", "public"' ])
      expect(connection).to have_received(:exec).with("SELECT 1")
      expect(connection).to have_received(:finish)
      credential.update!(payload: "rotated-password")
    end
    expect(credential.access_events.order(:id).pluck(:action)).to eq(%w[lease revoke lease revoke])
  end

  it "denies stale grants, revoked credentials, unknown consumers and out-of-scope callers before dialing" do
    expect(PG).not_to receive(:connect)
    expect(connections("other").list).to be_empty
    expect(connections("postgresql.admin", McpToolContext.new(surface: :admin, role: nil, user: Factories.user(admin: true))).list).to be_empty
    expect(service.find(profile.id)).to be_present
    [ { allowed_tools: [] }, { allowed_surfaces: [ "chat" ] }, { expires_at: 1.minute.ago },
      { target_constraints: { "allowed_hosts" => [ "elsewhere" ] } }, { revoked_at: Time.current } ].each do |attrs|
      original = credential.attributes.slice(*attrs.keys.map(&:to_s))
      credential.update!(attrs)
      expect(service.list).to be_empty
      expect(service.find(profile.id)).to be_nil
      expect(service.test(profile.id)).to include(success: false)
      expect { service.with_session(profile.id) { raise "unexpected" } }.to raise_error(described_class::Unavailable)
      credential.update!(original)
    end
  end

  it "refuses the saved target even with a password override when its credential was revoked" do
    credential.update!(revoked_at: Time.current)
    expect(PG).not_to receive(:connect)
    expect(service.test(profile.id, override_password: "replacement")).to include(success: false)
    expect(service.test(profile.id)).to include(success: false)
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(action: "use", result: "denied")
  end

  it "fails closed when the PostgreSQL driver cannot load and releases the lease" do
    allow(described_class::Postgresql).to receive(:require).and_call_original
    allow(described_class::Postgresql).to receive(:require).with("pg").and_raise(LoadError)
    expect(service.test(profile.id)).to include(success: false)
    expect(credential.access_events.last.action).to eq("revoke")
  end

  it "rejects an inaccessible first schema and closes the connection" do
    allow(PG).to receive(:connect).and_return(client)
    allow(client).to receive(:exec).with(/current_schema/).and_return(double(getvalue: "public"))
    expect(service.test(profile.id)).to include(success: false)
    expect(client).to have_received(:finish)
  end

  it "rejects multi-host and socket destinations even when named by the credential" do
    expect(PG).not_to receive(:connect)
    [ "one,two", "/tmp/socket", "@socket" ].each do |host|
      profile.update!(host:)
      credential.update!(target_constraints: { "allowed_hosts" => [ host ] })
      expect(service.test(profile.id)).to include(success: false)
    end
  end

  it "rechecks profile values before the next statement even if the timestamp is unchanged" do
    profile.update!(default_schema: "public")
    credential.update!(allowed_tools: %w[data_invariants database.scheduled_read])
    reader = connections("data_invariants").invariant_access(profile.id, background: true)
    allow(client).to receive(:set_notice_processor)
    expect(PG).to receive(:connect).and_yield(client)
    expect(client).to receive(:send_query).with("BEGIN READ ONLY")
    expect(client).not_to receive(:send_query_params)
    expect do
      reader.with_session(reader.resolve, timeout_ms: 500, target_id: 3, operation: :scan) do |session|
        session.send_query("BEGIN READ ONLY")
        profile.update_column(:default_database, "other")
        session.send_query_params("SELECT 1", [])
      end
    end.to raise_error(described_class::Unavailable)
    expect(credential.access_events.order(:id).pluck(:action)).to eq(%w[lease revoke])
  end

  it "keeps invariant sessions read-only and rejects access after grant withdrawal and lease release" do
    profile.update!(default_schema: "public", agentic_access_enabled: true)
    reader = connections("data_invariants").invariant_access(profile.id, background: true)
    expect(reader.resolve).to be_nil
    credential.update!(allowed_tools: %w[data_invariants database.scheduled_read])
    snapshot = reader.resolve
    expect(snapshot).to be_present
    allow(client).to receive(:set_notice_processor)
    expect(client).to receive(:send_query).with("BEGIN READ ONLY").once
    expect(client).not_to receive(:send_query_params)
    expect(PG).to receive(:connect).and_yield(client)
    retained = nil
    expect do
      reader.with_session(snapshot, timeout_ms: 500, target_id: 3, operation: :scan) do |session|
        retained = session
        expect(session).not_to respond_to(:password, :exec, :client)
        expect { session.send_query("BEGIN READ WRITE") }.to raise_error(described_class::Unavailable)
        session.send_query("BEGIN READ ONLY")
        expect { session.send_query_params("DELETE FROM accounts", []) }.to raise_error(described_class::Unavailable)
        credential.update!(allowed_tools: %w[data_invariants postgresql.read])
        session.send_query_params("SELECT 1", [])
      end
    end.to raise_error(described_class::Unavailable)
    expect { retained.send_query_params("SELECT 1", []) }.to raise_error(described_class::Unavailable)
    expect(credential.access_events.order(:id).pluck(:action)).to eq(%w[lease revoke])
  end

  it "denies a background invariant read without API scope and audits only the requested IDs" do
    profile.update!(default_schema: "public")
    credential.update!(allowed_surfaces: [ "admin" ], allowed_tools: %w[data_invariants database.scheduled_read])
    access = connections("data_invariants")
    expect(access.invariant_access(profile.id).resolve).to be_present
    reader = access.invariant_access(profile.id, background: true)
    expect(PG).not_to receive(:connect)
    expect { reader.resolve_for_use!(target_id: 4, operation: :scan) }.to raise_error(described_class::Unavailable)
    denied = CredentialStore::CredentialAccessEvent.last
    expect(denied).to have_attributes(result: "denied", surface: "api", tool_name: "database.scheduled_read")
    expect(denied.metadata).to eq("profile_id" => profile.id, "target_id" => 4, "operation" => "scan")
    PluginRecord.find_by!(name: "credential_store").update!(enabled: false)
    expect(access.invariant_access(profile.id).resolve).to be_nil
  end

  it "requires a separate scheduled grant and keeps that session read-only on writable profiles" do
    profile.update!(allow_writes: true, agentic_access_enabled: true)
    scheduled = connections("database.scheduled_read", McpToolContext.new(surface: :api, role: nil, user:))
    expect(scheduled.list).to be_empty
    credential.update!(allowed_tools: [ "database.scheduled_read" ])
    expect(scheduled.find(profile.id).allow_writes).to be(false)
    expect(PG).to receive(:connect).and_return(client)
    expect(client).to receive(:send_query_params).with("SELECT 1", []).ordered
    expect(client).to receive(:set_single_row_mode).ordered
    row = instance_double(PG::Result, check: nil, clear: nil)
    expect(row).to receive(:each).and_yield({ "value" => "1" })
    expect(client).to receive(:get_result).twice.ordered.and_return(row, nil)
    scheduled.with_session(profile.id) do |session|
      expect(session.query("SELECT 1")).to eq([ { "value" => "1" } ])
      expect { session.query("SELECT 1; COMMIT") }.to raise_error(described_class::Unavailable)
      expect { session.query("DELETE FROM reports") }.to raise_error(described_class::Unavailable)
    end
    expect(client).to have_received(:exec).with("BEGIN READ ONLY")
    expect(client).to have_received(:finish)
  end

  it "checks capability and target even on an administrator's agent context" do
    profile.update!(agentic_access_enabled: true)
    [ [ [], { "postgresql.read" => nil } ], [ [ "mysql.read" ], { "mysql.read" => nil } ],
      [ [ "postgresql.read" ], { "postgresql.read" => profile.id + 1 } ] ].each do |grants, scopes|
      caller_context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user:,
        granted_capabilities: grants, capability_scopes: scopes)
      expect(connections("postgresql.read", caller_context).find(profile.id)).to be_nil
    end
  end

  it "closes and releases on setup failure without returning or recording the secret" do
    allow(PG).to receive(:connect).and_return(client)
    allow(client).to receive(:exec_params).and_raise(PG::Error, "first-password")
    result = service.test(profile.id)
    expect(result).to include(success: false)
    expect(client).to have_received(:finish)
    expect(credential.access_events.order(:id).pluck(:action)).to eq(%w[lease revoke])
    expect([ result, credential.access_events.as_json ].to_json).not_to include("first-password")
  end

  it "invalidates a live reader on revocation and clears the handle on block exit" do
    allow(PG).to receive(:connect).and_return(client)
    expect(client).not_to receive(:send_query_params)
    held = nil
    service.with_session(profile.id) do |reader|
      held = reader
      expect(reader.inspect).not_to include("first-password")
      credential.update!(revoked_at: Time.current)
      expect { reader.query("SELECT 42") }.to raise_error(described_class::Unavailable)
    end
    credential.update!(revoked_at: nil)
    expect { held.query("SELECT 42") }.to raise_error(described_class::Unavailable)
    expect(client).to have_received(:finish)
  end

  it "does not reuse a browser's write grant for a restricted caller" do
    credential.update!(credential_type: "mysql_db_browser.connection", allowed_tools: [ "mysql_db_browser_execute_query" ])
    mysql = Factories.mysql_connection(host: profile.host, credential_store_credential_id: credential.id,
      agentic_access_enabled: true, allow_writes: true)
    caller_context = McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER, user:,
      granted_capabilities: [ "mysql.read" ], capability_scopes: { "mysql.read" => mysql.id })
    access = connections("mysql_db_browser_execute_query", caller_context)
    expect(access.find(mysql.id).allow_writes).to be(false)
    driver = instance_double(Mysql2::Client, close: nil)
    expect(Mysql2::Client).to receive(:new).once.and_return(driver)
    expect(driver).not_to receive(:query)
    access.with_mysql_client(mysql.id) do |session|
      expect { session.query("UPDATE reports SET amount = 0") }.to raise_error(described_class::Unavailable)
    end
    mysql.update!(agentic_access_enabled: false)
    expect(access.test(mysql.id)).to include(success: false)
  end

  it "keeps managed PostgreSQL secrets out of raw wrappers and rejects a different authorized tool" do
    expect(CredentialStore::ConsumerRegistry.plugin_managed_type?(credential.credential_type)).to be(true)
    profile.update!(agentic_access_enabled: true)
    caller_context = McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER, user:,
      permission_authorization: { tool_name: "another_tool" })
    access = connections("postgresql.read", caller_context)
    expect(access.list).to be_empty
    expect(access.find(profile.id)).to be_nil
    expect(PG).not_to receive(:connect)
    expect(access.test(profile.id)).to include(success: false)
  end

  it "fails closed after the credential provider is disabled" do
    expect(service.list).not_to be_empty
    PluginRecord.find_by!(name: "credential_store").update!(enabled: false)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    expect(connections("postgresql.admin")).to be_nil
    expect(service.test(profile.id)).to include(success: false)
  ensure
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  it "limits each schema consumer to its fixed catalog operations even on a writable profile" do
    mysql = Factories.mysql_connection(host: profile.host, credential_store_credential_id: credential.id,
      agentic_access_enabled: true, allow_writes: true)
    caller_context = McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER, user:)
    {
      "mysql_db_browser_list_databases" => [ :databases, :tables, "SCHEMATA" ],
      "mysql_db_browser_list_tables" => [ :tables, :columns, "TABLES" ],
      "mysql_db_browser_describe_table" => [ :columns, :databases, "COLUMNS" ]
    }.each do |consumer, (operation, forbidden, catalog)|
      credential.update!(credential_type: "mysql_db_browser.connection", allowed_tools: [ consumer ])
      access = connections(consumer, caller_context)
      driver = instance_double(Mysql2::Client)
      expect(Mysql2::Client).to receive(:new).once.and_return(driver)
      expect { access.with_session(mysql.id) { raise "unexpected" } }.to raise_error(described_class::Unavailable)
      expect { access.with_mysql_client(mysql.id) { raise "unexpected" } }.to raise_error(described_class::Unavailable)
      expect(driver).to receive(:query).with("START TRANSACTION READ ONLY")
      expect(driver).to receive(:query).with(a_string_including("FROM information_schema.#{catalog}")) do |sql|
        expect(sql).not_to include("UNION")
        []
      end
      expect(driver).to receive(:close)
      access.with_mysql_metadata(mysql.id) do |session|
        expect { session.query("SELECT * FROM users") }.to raise_error(described_class::Unavailable)
        expect { session.query(forbidden) }.to raise_error(described_class::Unavailable)
        expect(session.query(operation, database: "data' UNION SELECT 1", table: "reports")).to eq([])
        credential.update!(revoked_at: Time.current)
        expect { session.query(operation) }.to raise_error(described_class::Unavailable)
      end
      credential.update!(revoked_at: nil)
    end
  end

  it "opens a read-only MySQL transaction and closes the client on consumer failure" do
    credential.update!(credential_type: "mysql_db_browser.connection", allowed_tools: [ "database.scheduled_read" ])
    mysql = Factories.mysql_connection(host: profile.host, credential_store_credential_id: credential.id, allow_writes: true)
    session = connections("database.scheduled_read", McpToolContext.new(surface: :api, role: nil, user:))
    driver = instance_double(Mysql2::Client, close: nil)
    expect(Mysql2::Client).to receive(:new).with(hash_including(password: "first-password", read_timeout: 5)).and_return(driver)
    expect(driver).to receive(:query).with("START TRANSACTION READ ONLY")
    expect { session.with_session(mysql.id) { raise "first-password" } }.to raise_error(described_class::Unavailable) { |error|
      expect(error.message).to include(CredentialStore::Redaction::REDACTION)
      expect(error.message).not_to include("first-password")
    }
    expect(driver).to have_received(:close)
    expect(credential.access_events.last.action).to eq("revoke")
  end

  it "rejects reviewers, missing roles and mismatched surfaces before discovery or dialing" do
    credential.update!(credential_type: "mysql_db_browser.connection", allowed_surfaces: %w[workflow chat],
      allowed_tools: [ "mysql_db_browser_execute_query" ])
    mysql = Factories.mysql_connection(host: profile.host, credential_store_credential_id: credential.id,
      agentic_access_enabled: true, allow_writes: true)
    expect(Mysql2::Client).not_to receive(:new)
    [ [ :run, AgentRole::WORKFLOW_SECURITY_REVIEWER ], [ :chat, AgentRole::CHAT_EVALUATOR ],
      [ :chat, nil ], [ :run, AgentRole::CHAT_PLANNER ], [ :chat, AgentRole::WORKFLOW_IMPLEMENT ] ].each do |surface, role|
      access = connections("mysql_db_browser_execute_query", McpToolContext.new(surface:, role:, user:))
      expect(access.list).to be_empty
      expect(access.find(mysql.id)).to be_nil
      expect(access.test(mysql.id)).to include(success: false)
      expect { access.with_mysql_client(mysql.id) { raise "unexpected" } }.to raise_error(described_class::Unavailable)
    end
    implementer = McpToolContext.new(surface: :run, role: AgentRole::WORKFLOW_IMPLEMENT, user:)
    expect(connections("mysql_db_browser_execute_query", implementer).find(mysql.id).allow_writes).to be(true)
  end

  it "loads team and repository memberships once per listing and sees membership removal" do
    member = Factories.user(admin: false)
    team = Team.create!(name: "Reporting")
    membership = team.team_memberships.create!(user: member, role: "member")
    repository = Factories.repository(user:)
    team.team_repositories.create!(repository:, role: "read")
    credential.update!(scope_type: "team", scope_id: team.id)
    profile.update!(agentic_access_enabled: true)
    repo_credential = credential.dup
    repo_credential.update!(scope_type: "repository", scope_id: repository.id)
    access = connections("postgresql.read", McpToolContext.new(surface: :chat, role: AgentRole::CHAT_PLANNER,
      user: member, allowed_repository_ids: [ repository.id ]))
    expected_ids = [ profile.id ]
    measure = lambda do
      queries = []
      capture = lambda do |*args|
        sql = args.last[:sql]
        queries << sql if sql.match?(/FROM ["`]?\b(team_memberships|repository_memberships|team_repositories)\b/i)
      end
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        expect(access.list.map(&:id)).to match_array(expected_ids)
      end
      queries.size
    end

    add_pair = lambda do |i|
      expected_ids << profile.dup.tap { |copy| copy.update!(label: "Team #{i}") }.id
      expected_ids << profile.dup.tap { |copy| copy.update!(label: "Repository #{i}", credential_store_credential_id: repo_credential.id) }.id
    end
    add_pair.call(0)
    baseline = measure.call
    2.times { |i| add_pair.call(i + 1) }
    expect(measure.call).to eq(baseline)
    membership.destroy!
    expect(access.list).to be_empty
  end

  it "streams PostgreSQL results, clears oversized rows and releases the connection" do
    allow(PG).to receive(:connect).and_return(client)
    result = instance_double(PG::Result, check: nil, clear: nil)
    expect(client).to receive(:send_query_params).with("SELECT data", []).ordered
    expect(client).to receive(:set_single_row_mode).ordered
    expect(client).to receive(:get_result).ordered.and_return(result)
    expect(result).to receive(:each).and_yield({ "data" => "x" * described_class::Reader::MAX_BYTES })
    expect { service.with_session(profile.id) { |reader| reader.query("SELECT data") } }.to raise_error(described_class::Unavailable)
    expect(result).to have_received(:clear)
    expect(client).to have_received(:finish)
    expect(credential.access_events.last.action).to eq("revoke")
  end

  it "stops a MySQL stream at the row limit and invalidates the interrupted handle" do
    credential.update!(credential_type: "mysql_db_browser.connection", allowed_tools: [ "database.scheduled_read" ])
    mysql = Factories.mysql_connection(host: profile.host, credential_store_credential_id: credential.id)
    access = connections("database.scheduled_read", McpToolContext.new(surface: :api, role: nil, user:))
    driver = instance_double(Mysql2::Client, close: nil)
    allow(Mysql2::Client).to receive(:new).and_return(driver)
    expect(driver).to receive(:query).with("START TRANSACTION READ ONLY")
    rows_read = 0
    stream = Enumerator.new do |output|
      (described_class::Reader::MAX_ROWS + 1).times do
        rows_read += 1
        output << { "id" => 1 }
      end
      rows_read += 1
      raise "read beyond limit"
    end
    expect(driver).to receive(:query).with("SELECT id", stream: true, cache_rows: false).and_return(stream)
    access.with_session(mysql.id) do |reader|
      expect { reader.query("SELECT id") }.to raise_error(described_class::Unavailable)
      expect(rows_read).to eq(described_class::Reader::MAX_ROWS + 1)
      expect { reader.query("SELECT id") }.to raise_error(described_class::Unavailable)
    end
    expect(driver).to have_received(:close)
    expect(credential.access_events.last.action).to eq("revoke")
  end

  it "bounds a stalled stream by the remaining lease and closes the socket" do
    allow(PG).to receive(:connect).and_return(client)
    allow(client).to receive(:send_query_params)
    allow(client).to receive(:set_single_row_mode)
    # Simulate the driver stalling inside the lease deadline without waiting for real time.
    active_budget = nil
    allow(Timeout).to receive(:timeout).and_wrap_original do |original, seconds, *args, &block|
      previous = active_budget
      active_budget = seconds
      original.call(seconds, *args, &block)
    ensure
      active_budget = previous
    end
    allow(client).to receive(:get_result) do
      expect(active_budget).to be_within(0.001).of(2)
      raise Timeout::Error
    end
    started = Time.current
    allow(Time).to receive(:current).and_return(started)
    service.with_session(profile.id) do |reader|
      allow(Time).to receive(:current).and_return(started + CredentialStore::Broker::DEFAULT_LEASE_TTL - 2.seconds)
      expect { reader.query("SELECT 1") }.to raise_error(described_class::Unavailable)
      expect { reader.query("SELECT 1") }.to raise_error(described_class::Unavailable)
    end
    expect(client).to have_received(:get_result).once
    expect(client).to have_received(:finish)
  end
end
