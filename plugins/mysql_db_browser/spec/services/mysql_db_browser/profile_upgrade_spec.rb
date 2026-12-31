require "rails_helper"
require "pg"

RSpec.describe "DB Browser profile upgrade", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:base) { "/api/v1/app/admin/mysql_connections" }
  let(:input) do
    { engine: "postgresql", label: "Reports", host: "127.0.0.1", port: ENV.fetch("BROWSER_PG_PORT", 5432).to_i,
      username: "postgres", password: "hidden-password", default_database: "postgres", default_schema: "public",
      search_path: [ "public" ], agentic_access_enabled: true, allow_writes: true }
  end

  before do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    sign_in_as(admin)
  end

  def create_profile
    post base, params: { mysql_connection: input }, as: :json
    expect(response).to have_http_status(:created)
    expect(response.body).not_to include("hidden-password", "credential_store_credential_id")
    response.parsed_body.fetch("mysql_connection").fetch("id")
  end

  it "manages a verified read-only profile without leaking or silently redirecting its password" do
    id = create_profile
    expect(MysqlDbBrowser::ChatToolSet.coworker_discovery_state(nil)).to eq(:available)
    credential = CredentialStore::Credential.find(DatabaseProfile.find(id).credential_store_credential_id)
    expect(credential.payload).to eq("hidden-password")
    patch "#{base}/#{id}", params: { mysql_connection: { engine: "postgresql", label: "Renamed" } }, as: :json
    expect(response.parsed_body.fetch("mysql_connection")).to include("label" => "Renamed", "allow_writes" => false,
      "tls_mode" => "verify_full", "default_schema" => "public", "search_path" => [ "public" ])
    expect(credential.reload.payload).to eq("hidden-password")
    patch "#{base}/#{id}", params: { mysql_connection: { engine: "postgresql", host: "other" } }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(DatabaseProfile.find(id).host).to eq("127.0.0.1")
    get base
    expect(response.body).not_to include("hidden-password", "credential_store_credential_id")
    expect(response.parsed_body.fetch("postgresql_connections").pluck("id")).to eq([ id ])
    delete "#{base}/#{id}", params: { engine: "postgresql" }
    expect(response).to have_http_status(:no_content)
    expect(DatabaseProfile.exists?(id)).to be(false)
  end

  it "rejects insecure TLS and rolls back credential creation on invalid profiles" do
    expect {
      [ { tls_mode: "disable" }, { label: "" }, { password: "" } ].each do |attrs|
        post base, params: { mysql_connection: input.merge(attrs) }, as: :json
        expect(response).to have_http_status(:unprocessable_content)
      end
    }.not_to change(CredentialStore::Credential, :count)
  end

  it "denies testing, editing and deletion outside the saved credential scope" do
    id = create_profile
    sign_in_as(Factories.user(admin: true))
    expect(PG).not_to receive(:connect)
    post "#{base}/#{id}/test", params: { mysql_connection: { engine: "postgresql" } }, as: :json
    expect(response.parsed_body.fetch("success")).to be(false)
    patch "#{base}/#{id}", params: { mysql_connection: input.merge(label: "Replacement") }, as: :json
    expect(response).to have_http_status(:not_found)
    delete "#{base}/#{id}", params: { engine: "postgresql" }
    expect(response).to have_http_status(:not_found)
    expect(DatabaseProfile.find(id).label).to eq("Reports")
  end

  it "filters draft credentials from request logs and returns a localized driver failure" do
    allow(PG).to receive(:connect).and_raise(PG::Error, "hidden-password")
    post "#{base}/test", params: { mysql_connection: input }, as: :json
    expect(response.parsed_body).to include("success" => false, "error" => I18n.t("mysql_db_browser.test_failed"))
    expect(request.filtered_parameters.to_json).not_to include("hidden-password")
  end

  if ENV["BROWSER_MYSQL_PORT"] && ENV["BROWSER_PG_PORT"]
    require Rails.root.join("db/migrate/20261228234828_generalize_saved_database_profiles")

    after do
      DatabaseProfile.reset_column_information
      MysqlConnection.reset_column_information
    end

    it "opens an inline MySQL profile and a new PostgreSQL profile side by side through HTTP and MCP" do
      migration = GeneralizeSavedDatabaseProfiles.new
      migration.down
      DatabaseProfile.reset_column_information
      MysqlConnection.reset_column_information
      db = Mysql2::Client.new(host: "127.0.0.1", port: Integer(ENV.fetch("BROWSER_MYSQL_PORT")), username: "root")
      username = "legacy_#{SecureRandom.hex(6)}"
      db.query("CREATE USER '#{username}'@'%' IDENTIFIED BY 'old-password'")
      legacy = Factories.mysql_connection(host: "127.0.0.1", port: Integer(ENV.fetch("BROWSER_MYSQL_PORT")),
        username:, password: "old-password", default_database: "information_schema", agentic_access_enabled: true)
      migration.up
      DatabaseProfile.reset_column_information
      MysqlConnection.reset_column_information
      expect(MysqlConnection.find(legacy.id).password).to eq("old-password")
      post "#{base}/test", params: { mysql_connection: input }, as: :json
      expect(response.parsed_body).to include("success" => true)
      expect(DatabaseProfile.count).to eq(1)
      id = create_profile
      get base
      expect(response.parsed_body.fetch("mysql_connections").pluck("id")).to eq([ legacy.id ])
      expect(response.parsed_body.fetch("postgresql_connections").pluck("id")).to eq([ id ])
      expect(response.body).not_to include("old-password", "hidden-password")
      [ legacy.id, id ].each do |target|
        post "#{base}/#{target}/test", params: { mysql_connection: { engine: DatabaseProfile.find(target).engine } }, as: :json
        expect(response.parsed_body).to include("success" => true)
        get "#{base}/#{target}/schema"
        expect(response.parsed_body.fetch("databases")).not_to be_empty
        post "#{base}/#{target}/query", params: { mysql_query: { sql: "SELECT 1" } }, as: :json
        expect(response.parsed_body.fetch("rows").flatten.map(&:to_s)).to eq([ "1" ])
      end
      context = { chat_session: ChatSession.create!(user: admin) }
      mysql = MysqlDbBrowser::ListConnectionsTool.call(server_context: context)
      pg = MysqlDbBrowser::PostgresqlReadTool.call(server_context: context, action: "connections")
      expect(JSON.parse(mysql.content.first[:text]).fetch("mysql_connections").pluck("id")).to eq([ legacy.id ])
      expect(JSON.parse(pg.content.first[:text]).fetch("connections").pluck("id")).to eq([ id ])
    ensure
      db&.query("DROP USER IF EXISTS '#{username}'@'%'")
      db&.close
    end
  end
end
