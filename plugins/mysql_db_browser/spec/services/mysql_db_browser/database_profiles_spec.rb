require "rails_helper"

RSpec.describe "Saved database profile compatibility", type: :request do
  before { Current.api_user = admin }
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:context) { McpToolContext.new(surface: :admin, role: nil, user: admin) }

  it "keeps scoped credentials and access history after browser removal" do
    connection = Factories.mysql_connection
    credential = MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: admin)
    audit = CredentialStore::CredentialAccessEvent.record!(credential:, user: admin, surface: "admin",
      action: "create", result: "allowed", tool_name: "mysql_db_browser_admin")
    original = credential.reload.attributes_before_type_cast.dup
    orphan = Factories.mysql_connection
    removed = MysqlDbBrowser::CredentialMaterial.store!(orphan, "other", user: admin)
    orphan.destroy!
    purge = Syrus::PluginPurge.new("mysql_db_browser")
    allow(Syrus::PluginRegistry).to receive(:registered_names).and_wrap_original { |names| names.call - [ "mysql_db_browser" ] }
    allow(Syrus::PluginRegistry).to receive(:credential_type_owner).and_call_original
    allow(Syrus::PluginRegistry).to receive(:credential_type_owner).with(credential.credential_type).and_return(nil)
    expect(purge.report.other_data).to eq([ "1 plugin-managed encrypted credentials" ])
    expect(purge.purge!).to eq([ "1 plugin-managed encrypted credentials" ])
    expect(CredentialStore::Credential.exists?(removed.id)).to be(false)
    expect(Syrus::Host::DatabaseProfiles.find(connection.id, context:).credential_store_credential_id).to eq(credential.id)
    expect(credential.reload.attributes_before_type_cast).to eq(original)
    expect(audit.reload.credential_id).to eq(credential.id)
    expect(CredentialStore::ConsumerRegistry.plugin_managed_type?(credential.credential_type)).to be(true)
  end

  it "excludes PostgreSQL from MySQL routes, agent tools and direct clients" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    sign_in_as(admin)
    profile = DatabaseProfile.create!(label: "Reports", engine: "postgresql", host: "db", username: "reader",
      port: 5432, default_database: "sales", tls_mode: "verify_full", credential_store_credential_id: 42,
      agentic_access_enabled: true, allow_writes: true)
    get "/api/v1/app/admin/mysql_connections"
    expect(response.parsed_body.fetch("mysql_connections")).to be_empty
    delete "/api/v1/app/admin/mysql_connections/#{profile.id}"
    expect(response).to have_http_status(:not_found)
    expect(MysqlDbBrowser::AgenticAccess.safe_connection_metadata(context:)).to be_empty
    expect { MysqlDbBrowser::AgenticAccess.connection!(profile.id, context:) }
      .to raise_error(MysqlDbBrowser::AgenticAccess::ConnectionNotFound)
    expect(Mysql2::Client).not_to receive(:new)
    expect { MysqlDbBrowser::ConnectionTester.test(profile) }.to raise_error(ArgumentError)
    expect(profile.reload.engine).to eq("postgresql")
  end

  it "scrubs the leased password from SQL and driver failures before the query audit is saved" do
    connection = Factories.mysql_connection
    MysqlDbBrowser::CredentialMaterial.store!(connection, "sensitive-value", user: admin)
    client = instance_double(Mysql2::Client, close: nil)
    allow(Mysql2::Client).to receive(:new).and_return(client)
    allow(client).to receive(:query).and_raise(Mysql2::Error, "failure: sensitive-value")
    result = MysqlDbBrowser::QueryExecutor.new(connection, context:, tool_name: "mysql_db_browser_admin")
      .execute("SELECT 'sensitive-value'", user: admin)
    expect(result.to_json).not_to include("sensitive-value")
    expect(MysqlQueryAudit.last.attributes.to_json).not_to include("sensitive-value")
    expect(client).to have_received(:close)
  end

  it "requests hostname verification only for profiles configured for verified TLS" do
    connection = Factories.mysql_connection(tls_mode: "verify_full")
    client = instance_double(Mysql2::Client, query: [], close: nil)
    requested = nil
    allow(MysqlDbBrowser::ClientOptions).to receive(:client_factory).and_return(->(**options) {
      requested = options
      client
    })
    expect(MysqlDbBrowser::ConnectionTester.test(connection)).to eq(success: true)
    expect(requested).to include(ssl_mode: :verify_identity)
    expect(MysqlDbBrowser::ClientOptions.tls(nil)).to eq({})
    expect { MysqlDbBrowser::ClientOptions.tls("prefer") }.to raise_error(Mysql2::Error)
  end

  it "reaches the native connect only after identity verification is accepted" do
    stub_const("Mysql2::Client::SSL_MODE_VERIFY_IDENTITY", 5)
    expect_any_instance_of(Mysql2::Client).to receive(:ssl_mode=).with(5).and_return(0)
    expect_any_instance_of(Mysql2::Client).to receive(:connect).and_raise(Mysql2::Error, "reached native connect")

    result = MysqlDbBrowser::ConnectionTester.test(Factories.mysql_connection(tls_mode: "verify_full"))
    expect(result).to eq(success: false, error: "reached native connect")
  end

  [ nil, 1 ].each do |status|
    it "stops every client before connecting when the native SSL setter returns #{status.inspect}" do
      connection = Factories.mysql_connection(tls_mode: "verify_full")
      stub_const("Mysql2::Client::SSL_MODE_VERIFY_IDENTITY", 5)
      allow_any_instance_of(Mysql2::Client).to receive(:ssl_mode=).with(5).and_return(status)
      expect_any_instance_of(Mysql2::Client).not_to receive(:connect)

      expect(MysqlDbBrowser::ConnectionTester.test(connection)).to include(success: false, error: be_present)
      expect { MysqlDbBrowser::SchemaInspector.new(connection).databases }
        .to raise_error(MysqlDbBrowser::SchemaInspector::Unavailable)
      expect { MysqlDbBrowser::QueryExecutor.new(connection).execute("SELECT 1", user: admin) }
        .to raise_error(MysqlDbBrowser::QueryExecutor::Unavailable)
    end
  end
end
