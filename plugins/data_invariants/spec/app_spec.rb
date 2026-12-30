require "rails_helper"
require_relative "support/postgresql_commands"
require_relative "support/external_reader"
require "pg"

RSpec.describe "Data Invariants application", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:plugin) { PluginRecord.find_by!(name: "data_invariants") }
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "syrus") }
  let(:rule) { target.rules.create!(name: "Owners") }
  let(:other) { target.rules.create!(name: "Hidden") }
  let(:api) { "/api/v1/app/data_invariants" }
  let(:path) { "/data_invariants/rules/#{rule.id}" }

  before do
    PluginRecord.find_by!(name: "credential_store").update!(enabled: true)
    plugin.update!(enabled: true)
    sign_in_as(user)
  end

  def grant(resource = "rules")
    rule.view_grants.create!(resource: resource, user_id: user.id)
  end

  it "guards the shell, legacy links, sidebar and session API with current grants" do
    [ path, "/admin#{path}", "#{api}/rules", "#{api}/targets" ].each do |url|
      get url
      expect(response).to have_http_status(:not_found)
    end
    grant
    get "/api/v1/app/sidebar_pages"
    expect(response.parsed_body.fetch("pages")).to include(hash_including("path" => "/data_invariants", "order" => 37))
    get "/admin#{path}"
    expect(response).to redirect_to(path)
    get path
    expect(response).to have_http_status(:ok)
    get "#{api}/rules"
    expect(response.parsed_body.fetch("rules").pluck("id")).to eq([ rule.id ])
    get "#{api}/rules/#{other.id}"
    expect(response).to have_http_status(:not_found)
    get "/data_invariants/rules/#{other.id}"
    expect(response).to have_http_status(:not_found)
    get "#{api}/rules", headers: { "Authorization" => "Bearer #{user.generate_api_token!}" }
    expect(response).to have_http_status(:not_found)
    plugin.update!(enabled: false)
    [ path, "/admin#{path}", "#{api}/rules" ].each do |url|
      get url
      expect(response).to have_http_status(:not_found)
    end
  end

  it "separates read access from each mutation and from check history" do
    grant
    get "#{api}/rules/#{rule.id}"
    expect(response.parsed_body.fetch("rule")).to include("actions" => [], "checks" => false)
    get "#{api}/checks"
    expect(response).to have_http_status(:not_found)
    %w[test versions activate disable checks schedule].each do |action|
      post "#{api}/rules/#{rule.id}/#{action}", params: { draft: { sql: "SELECT 1" }, expected_number: 1,
        version_id: 1, operation: "full_reset", interval_seconds: 45 }, as: :json
      expect(response).to have_http_status(:not_found)
    end
    post "#{api}/targets/#{target.id}", params: { name: "Changed" }, as: :json
    expect(response).to have_http_status(:not_found)
    %w[activate edit].each { |action| target.action_grants.create!(action: action, user_id: user.id) }
    post "#{api}/rules/#{rule.id}/schedule", params: { interval_seconds: 45 }, as: :json
    expect(rule.reload.interval_seconds).to eq(45)
    expect(target.reload.name).to eq("Reports")
  end

  def scheduled_rule(adapter, credential)
    credential.update!(target_constraints: { allowed_hosts: [ "db.example.org" ] })
    profile = DatabaseProfile.create!(label: "Reports", engine: adapter, host: "db.example.org", port: 5432,
      username: "reader", default_database: "reports", default_schema: ("public" if adapter == "postgresql"), tls_mode: "verify_full",
      credential_store_credential_id: credential.id)
    remote = DataInvariants::Target.create!(name: "External", adapter: adapter, credential_id: credential.id, connection_id: profile.id)
    scheduled = remote.rules.create!(name: "Orders", interval_seconds: 3600)
    version = scheduled.versions.build(number: 1, sql: "SELECT id FROM orders", evaluation: { author_id: admin.id })
    version.save!(validate: false) # Stand in for an already published version without connecting to a database.
    scheduled.update_columns(enabled: true, active_version_id: version.id)
    scheduled.view_grants.create!(user_id: user.id, resource: "rules")
    %w[edit activate].each { |action| remote.action_grants.create!(user_id: user.id, action: action) }
    scheduled
  end

  it "checks the schedule editor's credential scope and surface independently of the publisher" do
    credential = CredentialStore::Credential.create!(name: "Reports", credential_type: "data_invariants.postgresql",
      scope_type: "instance", created_by: admin, payload: "private", allowed_surfaces: [ "admin" ], allowed_tools: %w[data_invariants database.scheduled_read])
    scheduled = scheduled_rule("postgresql", credential)
    url = "#{api}/rules/#{scheduled.id}/schedule"

    post url, params: { interval_seconds: 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(scheduled.reload.interval_seconds).to eq(3600)

    credential.update!(allowed_surfaces: %w[admin api], scope_type: "user", scope_id: admin.id)
    post url, params: { interval_seconds: 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(scheduled.reload.interval_seconds).to eq(3600)

    credential.update!(scope_type: "instance", scope_id: nil)
    post url, params: { interval_seconds: 60 }, as: :json
    expect(response).to have_http_status(:ok)
    expect(scheduled.reload.interval_seconds).to eq(60)
  end

  it "requires an active PostgreSQL credential permitting the invariant tool" do
    credential = CredentialStore::Credential.create!(name: "Reports", credential_type: "data_invariants.postgresql",
      scope_type: "instance", created_by: admin, payload: "private", allowed_tools: [ "other_tool" ])
    scheduled = scheduled_rule("postgresql", credential)
    url = "#{api}/rules/#{scheduled.id}/schedule"

    post url, params: { interval_seconds: 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(scheduled.reload.interval_seconds).to eq(3600)

    credential.update!(allowed_tools: %w[data_invariants database.scheduled_read])
    post url, params: { interval_seconds: 60 }, as: :json
    expect(response).to have_http_status(:ok)
    expect(scheduled.reload.interval_seconds).to eq(60)

    credential.update!(revoked_at: Time.current)
    post url, params: { interval_seconds: 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(scheduled.reload.interval_seconds).to eq(60)
    expect(credential.access_events.where(action: "lease")).to be_empty
  end

  it "requires the schedule editor's scheduled MySQL grant without leasing a password" do
    credential = CredentialStore::Credential.create!(name: "Reports", credential_type: "mysql_db_browser.connection",
      scope_type: "instance", created_by: admin, payload: "private", allowed_surfaces: %w[admin api],
      allowed_tools: [ "mysql_db_browser_admin" ])
    scheduled = scheduled_rule("mysql", credential)
    url = "#{api}/rules/#{scheduled.id}/schedule"

    post url, params: { interval_seconds: 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(scheduled.reload.interval_seconds).to eq(3600)

    credential.update!(allowed_tools: %w[data_invariants database.scheduled_read])
    post url, params: { interval_seconds: 60 }, as: :json
    expect(response).to have_http_status(:ok)
    expect(scheduled.reload.interval_seconds).to eq(60)
    expect(credential.access_events.where(action: "lease")).to be_empty
  end

  it "shows only authorized history with typed bounds and redacted failures" do
    version = rule.versions.build(number: 1, sql: "SELECT private", evaluation: { parameters: [ { value: "private" } ] })
    version.save!(validate: false) # Historical version, no live database.
    check = rule.checks.create!(target: target, rule_version: version, trigger_kind: "manual", state: "failed",
      scheduled_at: Time.current, started_at: 2.seconds.ago, finished_at: Time.current,
      failure: { code: "limit_exceeded", message: "private" }, runtime_usage: { truncated: true, deferrals: 2 },
      cursor_lower: [ 654321 ], cursor_upper: [ 654322 ], page_checkpoint: { key: [ "private" ] })
    grant("checks")
    get "#{api}/checks/#{check.id}"
    expect(response.body).not_to match(/private|65432/)
    expect(response.parsed_body.fetch("check")).to include("outcome" => "unknown", "version" => 1,
      "failure" => { "code" => "limit_exceeded" }, "truncated" => true, "deferrals" => 2,
      "duration_ms" => be_between(1999, 2100), "can_view_rule" => false)
    get "#{api}/rules/#{rule.id}/versions/#{version.id}"
    expect(response).to have_http_status(:not_found)
    target.action_grants.create!(action: "cursor", user_id: user.id)
    get "#{api}/checks/#{check.id}"
    expect(response.parsed_body.fetch("check")).to include("lower" => [ "654321" ], "upper" => [ "654322" ])
    grant
    get "#{api}/rules/#{rule.id}/versions/#{version.id}"
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to match(/private|credential_id/)
  end

  it "offers explicit local registration only for an authorized, matching read-only connection" do
    sign_in_as(admin)
    args = { name: "Local", adapter: "syrus" }
    post "#{api}/targets", params: args, as: :json
    expect(response).to have_http_status(:not_found)

    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    reader = Syrus::Host::MysqlConnection.new(label: "Reader", host: "db.example.org", port: 3306,
      username: "reader", default_database: "primary", allow_writes: false).tap(&:save!)
    credential = MysqlDbBrowser::CredentialMaterial.store!(reader, "private", user: admin)
    allow(DataInvariants::Database::LocalMysql).to receive(:primary).and_return(
      { adapter: "mysql2", host: reader.host, database: reader.default_database, username: "writer" })
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("SYRUS_INVARIANTS_READER_CREDENTIAL_ID").and_return(credential.id.to_s)

    expect { get api }.not_to change(DataInvariants::Target, :count)
    expect(response.parsed_body.fetch("local_target")).to be(true)
    post "#{api}/targets", params: args.merge(credential_id: credential.id), as: :json
    expect(response).to have_http_status(:not_found)
    post "#{api}/targets", params: args, as: :json
    expect(response.parsed_body.fetch("target")).to include("name" => "Local", "adapter" => "syrus")
    expect(response.body).not_to match(/credential_id|private|db.example.org/)
    expect(DataInvariants::Target.find_by!(name: "Local").credential_id).to be_nil
  end

  context "with a DB Browser PostgreSQL profile" do
    let(:client) { instance_double(PG::Connection) }
    include_context "responsive PostgreSQL connection"

    it "requires explicit tool and host grants at registration and read time" do
      sign_in_as(admin)
      PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
      context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: admin)
      attributes = { label: "Sales", host: "sales.example.org", port: 5432, username: "reader",
        default_database: "sales", default_schema: "public", search_path: [ "public" ] }
      saved = MysqlDbBrowser::PostgresqlProfile.new(context).save(id: nil, attributes:, password: "browser-password") do
        { scope_type: "user", scope_id: admin.id }
      end
      args = { name: "Sales", adapter: "postgresql", connection_id: saved.fetch(:id) }
      credential = CredentialStore::Credential.find(DatabaseProfile.find(saved.fetch(:id)).credential_store_credential_id)
      post "#{api}/targets", params: args, as: :json
      expect(response).to have_http_status(:not_found)
      credential.update!(allowed_tools: credential.allowed_tools + [ "data_invariants" ])
      post "#{api}/targets", params: args, as: :json
      expect(response).to have_http_status(:ok)
      remote = DataInvariants::Target.find_by!(name: "Sales")
      expect(remote.connection_id).to eq(saved.fetch(:id))
      expect(response.parsed_body.fetch("target")).to include("connection_id" => remote.connection_id)
      expect(response.body).not_to match(/credential_id|browser-password|sales.example.org/)
      expect(DataInvariants::ProfileMigration.new(user: admin).call.sole[:status]).to eq("bound")

      expect(PG).to receive(:connect).once.with(hash_including(host: "sales.example.org", dbname: "sales",
        user: "reader", password: "browser-password", sslmode: "verify-full")).and_yield(client)
      allow(client).to receive(:set_notice_processor)
      allow(client).to receive(:type_map_for_results=)
      allow(client).to receive(:send_query)
      expect(client).to receive(:send_query_params).with("SELECT 1", [])
      allow(client).to receive(:set_single_row_mode)
      allow(client).to receive(:get_result).and_return(nil)
      database = remote.database(context:)
      expect(database.each_row("SELECT 1") { }).to eq(0)
      credential.update!(target_constraints: {})
      get "#{api}/targets/#{remote.id}"
      expect(response.parsed_body.fetch("target")).not_to have_key("connection_id")
      expect { database.server_time }.to raise_error(DataInvariants::Database::Unavailable)
      credential.update!(target_constraints: { allowed_hosts: [ attributes[:host] ] }, allowed_tools: [])
      expect { database.server_time }.to raise_error(DataInvariants::Database::Unavailable)
    end
  end

  it "accepts only compatible brokered handles when registering a target" do
    sign_in_as(admin)
    credential = CredentialStore::Credential.create!(name: "Reports", credential_type: "data_invariants.postgresql",
      scope_type: "instance", created_by: admin, payload: "private",
      allowed_tools: [ "data_invariants" ], target_constraints: { allowed_hosts: [ "reports.example.org" ] })
    profile = DatabaseProfile.create!(label: "Reports", engine: "postgresql", host: "reports.example.org", port: 5432,
      username: "reader", default_database: "reports", default_schema: "public", tls_mode: "verify_full",
      credential_store_credential_id: credential.id)
    args = { name: "Orders", adapter: "mysql", connection_id: profile.id }
    post "#{api}/targets", params: args, as: :json
    expect(response).to have_http_status(:not_found)
    post "#{api}/targets", params: args.merge(adapter: "postgresql"), as: :json
    expect(response.parsed_body.dig("target", "name")).to eq("Orders")
    expect(response.body).not_to match(/private|credential_id/)
  end

  it "shows only authorized binding IDs to connection managers and preserves them on rename" do
    credential = CredentialStore::Credential.create!(name: "Reports", credential_type: "data_invariants.postgresql",
      scope_type: "user", scope_id: user.id, created_by: admin, allowed_surfaces: [ "api" ], payload: "private",
      allowed_tools: [ "data_invariants" ], target_constraints: { allowed_hosts: [ "reports.example.org" ] })
    primary = DatabaseProfile.create!(label: "Primary", engine: "postgresql", host: "reports.example.org", port: 5432,
      username: "reader", default_database: "reports", default_schema: "public", tls_mode: "verify_full",
      credential_store_credential_id: credential.id)
    replica = primary.dup
    replica.update!(label: "Replica")
    remote = DataInvariants::Target.create!(name: "External", adapter: "postgresql", credential_id: credential.id,
      connection_id: primary.id, replica_connection_id: replica.id, replica_credential_id: credential.id)
    remote.action_grants.create!(action: "test", user_id: user.id)
    url = "#{api}/targets/#{remote.id}"
    get url
    expect(response.parsed_body.fetch("target").keys).not_to include("connection_id", "replica_connection_id")
    remote.action_grants.create!(action: "connections", user_id: user.id)
    post url, params: { name: "Renamed", connection_id: "" }, as: :json
    expect(response.parsed_body.fetch("target")).to include("connection_id" => primary.id, "replica_connection_id" => replica.id, "in_use" => true)
    expect(response.body).not_to match(/credential_id|private|reports.example.org/)
    credential.update!(scope_id: admin.id)
    get url
    expect(response.parsed_body.fetch("target").keys).not_to include("connection_id", "replica_connection_id")
  end

  context "with saved profiles" do
    include_context "authorized external invariant reader"
    let(:engine) { "postgresql" }
    let(:browser) { PluginRecord.find_by!(name: "mysql_db_browser") }
    let(:url) { "#{api}/targets/#{target.id}" }

    def activate_fixture(owner)
      version = owner.versions.build(number: 1, sql: "SELECT id FROM orders", evaluation: {
        target_id: target.id, credential_id: credential.id, connection_id: target.read_connection_id,
        adapter: engine, identity_columns: [ "id" ], identity_generation: 1
      }.stringify_keys)
      version.save!(context: :publication)
      owner.update_columns(enabled: true, active_version_id: version.id)
      version
    end

    it "omits credential-like labels and database names from options" do
      target.action_grants.create!(user_id: user.id, action: "connections")
      profile.update!(label: "api_key=abc123", default_database: "Bearer abc123")
      get url
      expect(response.parsed_body.dig("target", "connections").sole).to eq(
        "id" => profile.id, "engine" => engine, "schema" => "public")
      expect(response.body).not_to include("abc123")
    end

    it "omits bare tokens from connection options for scoped users" do
      target.action_grants.create!(user_id: user.id, action: "connections")
      profile.update!(label: "ghp_" + "a" * 36, default_database: "sk-" + "b" * 32)
      get url
      expect(response.parsed_body.dig("target", "connections").sole).to eq(
        "id" => profile.id, "engine" => engine, "schema" => "public")
    end

    it "rejects a primary reused as its own replica before changing any rules" do
      sign_in_as(admin)
      replica = profile.dup
      replica.update!(label: "Replica")
      target.update!(replica_connection_id: replica.id, replica_credential_id: credential.id)
      version = activate_fixture(rule)
      post url, params: { name: "Changed", connection_id: profile.id.to_s, replica_connection_id: profile.id, confirm_reset: true }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(target.reload.attributes.values_at("connection_id", "replica_connection_id")).to eq([ profile.id, replica.id ])
      expect(rule.reload).to have_attributes(enabled: true, active_version_id: version.id)
    end

    it "blocks saved tests pending republication even when the same profile is selected again" do
      sign_in_as(admin)
      version = activate_fixture(rule)
      post url, params: { name: target.name, connection_id: profile.id, confirm_reset: true }, as: :json
      expect(response).to have_http_status(:ok)
      expect(rule.reload).to be_connection_changed
      expect(PG).not_to receive(:connect)
      post "#{api}/rules/#{rule.id}/test", params: { version_id: version.id }, as: :json
      expect(response).to have_http_status(:not_found)
    end

    it "stops checks in one batch and blocks saved tests across a shared-credential remap" do
      sign_in_as(admin)
      version = activate_fixture(rule)
      second = activate_fixture(other)
      draft = target.rules.create!(name: "Draft")
      waiting = target.rules.create!(name: "Waiting")
      waiting_version = activate_fixture(waiting)
      queued = [ version, waiting_version ].map do |published|
        published.rule.checks.create!(target:, rule_version: published, scheduled_at: Time.current, trigger_kind: "manual")
      end
      running = other.checks.create!(target:, rule_version: second, scheduled_at: Time.current, trigger_kind: "manual", state: "running")
      replacement = profile.dup
      replacement.update!(label: "Archive", default_database: "archive")
      metrics = capture_performance_budget do
        post url, params: { name: target.name, connection_id: replacement.id, confirm_reset: true }, as: :json
      end
      # At most one bulk write for each distinct transition, independent of the number of rules.
      updates = metrics.fetch(:queries).grep(/\AUPDATE .*?data_invariants_checks/i)
      expect(updates.size).to be <= 2
      expect(response).to have_http_status(:ok)
      expect([ rule.reload, other.reload, waiting.reload ]).to all(be_connection_changed)
      expect(draft.reload).not_to be_connection_changed
      expect(queued.map(&:reload)).to all(have_attributes(state: "disabled", finished_at: be_present))
      expect(running.reload).to have_attributes(state: "disabling", finished_at: nil)
      expect(PG).not_to receive(:connect)
      post "#{api}/rules/#{rule.id}/test", params: { version_id: version.id }, as: :json
      expect(response).to have_http_status(:not_found)
    end

    it "separates scoped selection, browser administration and target grants" do
      browser.update!(enabled: false)
      target.action_grants.create!(user_id: user.id, action: "test")
      alternate = profile.dup
      alternate.update!(label: "Archive")
      params = { name: "Updated", connection_id: alternate.id }
      get url
      expect(response.parsed_body.fetch("target")).not_to have_key("connections")
      post url, params:, as: :json
      expect(response).to have_http_status(:not_found)
      target.action_grants.create!(user_id: user.id, action: "connections")
      get url
      data = response.parsed_body.fetch("target")
      expect(data.fetch("connections")).to include({ "id" => alternate.id, "engine" => engine,
        "label" => "Archive", "database" => "reports", "schema" => "public" })
      expect(response.body).not_to match(/management_path|db.example.org|reader|credential|private/)
      post url, params:, as: :json
      expect(response).to have_http_status(:ok)
      expect(target.reload.connection_id).to eq(alternate.id)
      browser.update!(enabled: true)
      get url
      expect(response.body).not_to include("management_path")
      post "/api/v1/app/admin/mysql_connections", params: {}, as: :json
      expect(response.status).to be_in([ 403, 404 ])
      sign_in_as(admin)
      get "#{api}/targets"
      expect(response.parsed_body["management_path"]).to eq("/db_browser")
      browser.update!(enabled: false)
      get "#{api}/targets"
      expect(response.parsed_body).not_to have_key("management_path")
    end

    it "rejects mixed references, revoked scope and browser-only access without leaking profile data" do
      target.action_grants.create!(user_id: user.id, action: "connections")
      params = { name: "Changed", connection_id: profile.id }
      [ { credential_id: credential.id }, { label: "Reports" }, { connection_id: [ profile.id ] },
        { replica_connection_id: profile.id }, { password: "private" } ].each do |extra|
        post url, params: params.merge(extra), as: :json
        expect(response).to have_http_status(:not_found)
      end
      [ { scope_type: "user", scope_id: admin.id }, { scope_type: "instance", scope_id: nil, allowed_tools: [ "postgresql.read" ] } ].each do |change|
        credential.update!(change)
        get url
        expect(response.parsed_body.dig("target", "connections")).to eq([])
        post url, params:, as: :json
        expect(response).to have_http_status(:not_found)
        expect(response.body).not_to match(/Reports|private|credential|db.example.org/)
      end
      expect(target.reload.name).to eq("Reports")
    end
  end

  it "requires a separate grant for connection changes and never returns credential handles" do
    target.action_grants.create!(action: "connections", user_id: user.id)
    post "#{api}/targets/#{target.id}", params: { name: "Renamed" }, as: :json
    expect(target.reload.name).to eq("Renamed")
    expect(response.body).not_to include("credential_id")
    post "#{api}/targets", params: { name: "New", adapter: "syrus" }, as: :json
    expect(response).to have_http_status(:not_found)
    get "#{api}/rules"
    expect(response).to have_http_status(:not_found)
  end

  it "retests immutable definitions, checks the caller's credential and rechecks app authority in workers" do
    credential = CredentialStore::Credential.create!(name: "External", credential_type: "credential_store.postgresql_connection",
      scope_type: "instance", created_by: admin, payload: "private", allowed_surfaces: [ "admin" ],
      allowed_tools: %w[data_invariants database.scheduled_read], target_constraints: { allowed_hosts: [ "db.example.org" ] })
    profile = DatabaseProfile.create!(label: "Users", engine: "postgresql", host: "db.example.org", port: 5432,
      username: "reader", default_database: "reports", default_schema: "public", tls_mode: "verify_full",
      credential_store_credential_id: credential.id)
    remote = DataInvariants::Target.create!(name: "External", adapter: "postgresql", credential_id: credential.id, connection_id: profile.id)
    %w[edit activate cursor test run].each { |action| remote.action_grants.create!(user_id: user.id, action: action) }
    draft = { sql: "SELECT id FROM users WHERE id > ?", parameters: [ { name: "minimum", type: "integer", value: "9007199254740993" } ],
      identity_columns: [ "id" ], cursor: { strategy: "append_only", columns: [ "id" ],
        overlap: "9007199254740993", reconcile_interval_seconds: "9223372036854775807" },
      pagination: { columns: [ "id" ], page_size: 2 } }
    post "#{api}/targets/#{remote.id}/test", params: { draft: draft }, as: :json
    expect(response).to have_http_status(:not_found)
    credential.update!(allowed_surfaces: [ "api" ])
    source = DataInvariants::Database::Source.new("private", 1)
    # Stand in for a read-only server at the driver boundary.
    database = remote.database(context: Syrus::Host::ToolContext.new(surface: :api, role: nil, user: user))
    allow(database).to receive(:source_current?).and_return(true)
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(remote, context: have_attributes(user: user, surface: :api)).and_return(database)
    allow(database).to receive(:authorize_execution!).with(have_attributes(user: user, surface: :api))
    allow(database).to receive(:preview) do |_, binds:, on_plan:, on_columns:, **|
      expect(binds.first.value).to eq(9_007_199_254_740_993)
      on_plan.call("type" => "ALL", "key" => nil, "Extra" => "private")
      2.times { |pass| on_columns.call([ "id" ], pass) }
      source
    end
    allow(database).to receive(:verify) do |_, on_columns:, **|
      2.times { |pass| on_columns.call([ "id" ], pass) }
      source
    end
    malformed = draft.merge(parameters: [ { name: "minimum", type: "integer", value: "9007199254740993x" } ])
    post "#{api}/targets/#{remote.id}/test", params: { draft: malformed }, as: :json
    expect(response.parsed_body.fetch("status")).to eq("invalid_definition")
    %w[9007199254740993x 9223372036854775808].each do |overlap|
      invalid = draft.merge(cursor: draft[:cursor].merge(overlap: overlap))
      post "#{api}/targets/#{remote.id}/test", params: { draft: invalid }, as: :json
      expect(response.parsed_body.fetch("status")).to eq("invalid_definition")
    end
    expect(database).not_to have_received(:preview)

    post "#{api}/targets/#{remote.id}/rules", params: { name: "Users", draft: draft }, as: :json
    expect(response.parsed_body.dig("test", "warnings")).to include("review_full_scan_filters", "check_indexes_on_filter_and_order_columns")
    expect(response.body).not_to include("private")
    saved = remote.rules.sole
    url = "#{api}/rules/#{saved.id}"
    expect(saved.current_version.evaluation.dig("parameters", 0, "value")).to eq(9_007_199_254_740_993)
    stored_cursor = draft[:cursor].stringify_keys.merge("overlap" => 9_007_199_254_740_993, "reconcile_interval_seconds" => 2**63 - 1)
    expect(saved.current_version.evaluation.fetch("cursor")).to eq(stored_cursor)
    get "#{url}/versions/#{saved.current_version.id}"
    expect(response.parsed_body.dig("version", "definition", "cursor")).to eq(draft[:cursor].stringify_keys)
    reopened = response.parsed_body.dig("version", "draft")
    expect(reopened.fetch("cursor")).to eq(draft[:cursor].stringify_keys)
    expect(reopened.dig("parameters", 0, "value")).to eq("9007199254740993")
    post "#{url}/versions", params: { draft: reopened, expected_number: 1 }, as: :json
    expect(saved.versions.count).to eq(2)
    expect(saved.current_version.evaluation.fetch("cursor")).to eq(stored_cursor)
    activation = { version_id: saved.current_version.id, operation: "full_reset" }
    allow(database).to receive(:preview).and_raise(DataInvariants::Database::Unavailable)
    post "#{url}/activate", params: activation, as: :json
    expect(response.parsed_body.fetch("status")).to eq("invalid_activation")
    expect(saved.reload).not_to be_enabled
    allow(database).to receive(:preview) do |_, on_columns:, **|
      2.times { |pass| on_columns.call([ "id" ], pass) }
      source
    end
    post "#{url}/activate", params: activation, as: :json
    expect(saved.reload).to be_enabled
    post "#{url}/checks", params: activation.slice(:version_id), as: :json
    manual = saved.checks.sole
    expect(manual.runtime_usage).to include("app" => true)
    remote.action_grants.find_by!(action: "run").destroy!
    expect(database).not_to receive(:scan)
    DataInvariants::CheckJob.perform_now(manual.id)
    expect(manual.reload.state).to eq("unavailable")
    DataInvariants::Scheduler.due!(saved)
    expect(saved.checks.last.runtime_usage).to include("app" => true)
  end
end
