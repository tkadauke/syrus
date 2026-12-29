require "rails_helper"
require "pg"

RSpec.describe CredentialStore::DatabaseConnections do
  let(:user) { Factories.user(admin: true) }
  let(:context) { McpToolContext.new(surface: :admin, role: nil, user:) }
  let(:credential) do
    CredentialStore::Credential.create!(name: "reporting", created_by: user, scope_type: "user", scope_id: user.id,
      credential_type: "credential_store.postgresql_connection", payload: "first-password",
      allowed_surfaces: %w[admin api chat], allowed_tools: %w[postgresql.admin postgresql.read],
      target_constraints: { "allowed_hosts" => [ "db.example.org" ] })
  end
  let!(:profile) do
    DatabaseProfile.create!(label: "Warehouse", engine: "postgresql", host: "db.example.org", port: 5432,
      username: "reader", default_database: "warehouse", default_schema: 'my"schema', search_path: %w[public],
      tls_mode: "verify_full", credential_store_credential_id: credential.id)
  end
  let(:service) { connections("postgresql.admin") }
  let(:client) { instance_double(PG::Connection, finish: nil) }

  def connections(consumer, caller_context = context)
    Syrus::Host::DatabaseProfiles.connections(context: caller_context, consumer:)
  end

  before do
    allow(client).to receive(:quote_ident) { |name| PG::Connection.quote_ident(name) }
    allow(client).to receive(:exec_params).and_return([])
    allow(client).to receive(:exec).and_return(double(getvalue: 'my"schema'))
  end

  it "tests without the browser, verifies TLS, binds the quoted schema path and releases each fresh lease" do
    expect(service.list.map(&:id)).to eq([ profile.id ])
    expect(service.find(profile.id).to_h.keys).not_to include(:username, :host, :credential_store_credential_id)
    %w[first-password rotated-password].each do |password|
      expect(PG).to receive(:connect).with(hash_including(host: profile.host, dbname: "warehouse",
        password:, sslmode: "verify-full", connect_timeout: 5, options: /statement_timeout/)).and_return(client)
      expect(service.test(profile.id)).to eq(success: true)
      credential.update!(payload: "rotated-password")
    end
    expect(client).to have_received(:exec_params).with(/set_config/, [ '"my""schema", "public"' ]).twice
    expect(client).to have_received(:exec).with("SELECT 1").twice
    expect(client).to have_received(:finish).twice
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

  it "requires a separate scheduled grant and keeps that session read-only on writable profiles" do
    profile.update!(allow_writes: true, agentic_access_enabled: true)
    scheduled = connections("database.scheduled_read", McpToolContext.new(surface: :api, role: nil, user:))
    expect(scheduled.list).to be_empty
    credential.update!(allowed_tools: [ "database.scheduled_read" ])
    expect(scheduled.find(profile.id).allow_writes).to be(false)
    expect(PG).to receive(:connect).and_return(client)
    scheduled.with_session(profile.id) do |session|
      expect(session.query("SELECT 1")).to eq([])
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
    held = nil
    service.with_session(profile.id) do |reader|
      held = reader
      expect(reader.inspect).not_to include("first-password")
      credential.update!(revoked_at: Time.current)
      expect { reader.query("SELECT 42") }.to raise_error(described_class::Unavailable)
    end
    credential.update!(revoked_at: nil)
    expect { held.query("SELECT 42") }.to raise_error(described_class::Unavailable)
    expect(client).not_to have_received(:exec_params).with("SELECT 42", [])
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
    allow(CredentialStore).to receive(:enabled?).and_return(false)
    expect(connections("postgresql.admin")).to be_nil
    expect(service.test(profile.id)).to include(success: false)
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
    expect { session.with_session(mysql.id) { raise "first-password" } }.to raise_error(described_class::Unavailable, /redacted/)
    expect(driver).to have_received(:close)
    expect(credential.access_events.last.action).to eq("revoke")
  end
end
