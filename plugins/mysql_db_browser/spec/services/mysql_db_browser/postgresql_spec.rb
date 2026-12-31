require "rails_helper"
require "pg"

RSpec.describe "PostgreSQL browser", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:chat) { ChatSession.create!(user: admin) }
  let_it_be(:credential) do
    CredentialStore::Credential.create!(name: "reports", created_by: admin, scope_type: "user", scope_id: admin.id,
      credential_type: "credential_store.postgresql_connection", payload: "hidden-password",
      allowed_surfaces: %w[admin workflow chat], allowed_tools: %w[postgresql.admin postgresql.read],
      target_constraints: { "allowed_hosts" => [ "127.0.0.1" ] })
  end
  let!(:profile) do
    DatabaseProfile.create!(label: "Reports", engine: "postgresql", host: "127.0.0.1", username: "postgres",
      port: ENV.fetch("BROWSER_PG_PORT", 5432), default_database: "postgres", tls_mode: "verify_full",
      credential_store_credential_id: credential.id, allow_writes: true, agentic_access_enabled: true)
  end
  let(:path) { "/api/v1/app/admin/mysql_connections/#{profile.id}" }
  let(:tool) { MysqlDbBrowser::PostgresqlReadTool }

  before do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
  end

  it "classifies nested queries and rejects modifying, locking and executing forms before dialing" do
    sign_in_as(admin)
    expect(PG).not_to receive(:connect)
    descriptor = MysqlDbBrowser::PermissionProvider.capability_descriptor("postgresql.query/read@v1")
    expect(descriptor.redact(action: "query", sql: "secret", binds: [ "secret" ])).to eq("action" => "query")
    expect(descriptor.resource_scope_for(profile_id: profile.id)).to eq("profile_id" => profile.id)
    expect(descriptor.classify(action: "query", sql: "WITH x AS (SELECT $$;$$) SELECT * FROM x")).to include(confidence: :certain)
    [ "DELETE FROM x", "SELECT 1; SELECT 2", "WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x",
      "SELECT * INTO TEMP t FROM x", "SELECT * FROM x FOR KEY SHARE", "EXPLAIN (ANALYZE true) SELECT 1",
      "EXPLAIN DELETE FROM t", 'SELECT pg_catalog."pg_advisory_lock"(1)', "SELECT set_config('x','y',false)" ].each do |sql|
      expect(descriptor.classify(action: "query", sql:)).to include(confidence: :ambiguous)
      post "#{path}/query", params: { mysql_query: { sql: } }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(MysqlQueryAudit.last).to have_attributes(database_profile: profile, user: admin, success: false,
        statement: "/* SQL rejected before execution */")
    end
  end

  it "separates MySQL permissions and rejects inaccessible profiles before opening a socket" do
    expect(PG).not_to receive(:connect)
    expect(MysqlDbBrowser::ChatToolSet.tool_definitions.map { |t| t[:name] }).to include("postgresql_read")
    expect(MysqlDbBrowser::AgenticAccess.safe_connection_metadata(context: McpToolContext.from_server_context(chat_session: chat))).to be_empty
    sign_in_as(Factories.user)
    get "#{path}/schema"
    expect(response).to have_http_status(:forbidden)
    profile.update!(agentic_access_enabled: false)
    expect(tool.call(server_context: { chat_session: chat }, action: "schemas", profile_id: profile.id)).to be_error
    profile.update!(agentic_access_enabled: true)
    credential.update!(allowed_tools: %w[postgresql.admin])
    expect(tool.call(server_context: { chat_session: chat }, action: "query", profile_id: profile.id, sql: "SELECT 1")).to be_error
  end

  it "authorizes reads only on the profile named by a permission rule" do
    draft = Permissions::RuleDraft.new(user: admin, attributes: {
      "capability" => "postgresql.read@v1", "operation" => "postgresql.query/read@v1",
      "policy" => "allow", "duration" => "permanent", "subject_selector_type" => "interactive_chat",
      "resource_scope" => { "profile_id" => profile.id }, "constraints" => {}
    })
    preview = draft.preview
    expect(preview).to be_valid, preview.errors.inspect
    draft.apply!(digest: preview.digest, actor: admin)
    descriptor = Permissions::Catalog.find!(capability: "postgresql.read@v1", operation: "postgresql.query/read@v1")
    authorize = lambda do |id|
      arguments = { action: "query", profile_id: id, sql: "SELECT 1" }
      Permissions::Management.new(admin).authorize(descriptor:, role: AgentRole::CHAT_PLANNER,
        resource_scope: descriptor.resource_scope_for(arguments), arguments:,
        context: { role: AgentRole::CHAT_PLANNER, subject_selector_type: "interactive_chat" })
    end
    expect(authorize.call(profile.id)).to be_authorized
    expect(authorize.call(profile.id + 1)).not_to be_authorized
  end

  it "lists only authorized saved profiles and never exposes credentials or a write flag" do
    sign_in_as(admin)
    get "/api/v1/app/admin/mysql_connections"
    expect(response.parsed_body.fetch("postgresql_connections").sole).to include("id" => profile.id, "allow_writes" => false)
    result = tool.call(server_context: { chat_session: chat, permission_authorization: { tool_name: "postgresql_read" } }, action: "connections")
    row = JSON.parse(result.content.first[:text]).fetch("connections").sole
    expect(row).to include("id" => profile.id, "allow_writes" => false)
    expect(row.keys).not_to include("username", "host", "credential_store_credential_id")
    credential.update!(revoked_at: Time.current)
    get "/api/v1/app/admin/mysql_connections"
    expect(response.parsed_body.fetch("postgresql_connections")).to be_empty
  end

  # Exercise the real reader with driver doubles in this process. The TLS
  # fixture below also covers the subprocess and its bounded JSON transport.
  def use_driver_double(&reply)
    allow(ProcessRunner).to receive(:new).and_wrap_original do |build, **options|
      runner = build.call(**options)
      next runner unless options.fetch(:command).include?(CredentialStore::PostgresqlReader::ENTRY_POINT)

      allow(runner).to receive(:capture) do
        request = JSON.parse(options.fetch(:stdin_data), symbolize_names: true)
        data = reply ? reply.call(request) : CredentialStore::PostgresqlReader.read(**request)
        result = ProcessRunner::Result.new(exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
          operator_killed: false, aliveness_failed: false, duration_s: 0, spawned_process_id: nil)
        ProcessRunner::CaptureResult.new(result:, stdout: JSON.generate(data), stderr: "", stdout_truncated: false, stderr_truncated: false)
      end
      runner
    end
  end

  it "filters the complete SQL payload from Rails request logs, even on rejection" do
    sign_in_as(admin)
    log = StringIO.new
    logger = ActiveSupport::Logger.new(log)
    allow_any_instance_of(ActionController::LogSubscriber).to receive(:logger).and_return(logger)
    post "#{path}/query", params: { mysql_query: { sql: "DELETE FROM sensitive_table", binds: [ "sentinel-bind" ] } }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(log.string).to include("mysql_query", "[FILTERED]")
    expect(log.string).not_to include("sentinel-bind")
    expect(log.string).not_to include("sensitive_table")
  end

  it "refuses a single oversized wire field before copying its value" do
    use_driver_double
    client = instance_double(PG::Connection, finish: nil, exec: nil, send_query_params: nil, set_single_row_mode: nil, cancel: nil)
    allow(PG).to receive(:connect).and_return(client)
    row = instance_double(PG::Result, check: nil, fields: [ "data" ], ntuples: 1, clear: nil)
    expect(row).to receive(:getlength).with(0, 0).and_return(1_000_001)
    expect(row).not_to receive(:values)
    allow(client).to receive(:get_result).and_return(row)
    result = tool.call(server_context: { chat_session: chat }, action: "query", profile_id: profile.id,
      sql: "SELECT repeat('x', 1000001)", limit: 1)
    expect(result).to be_error
    expect(client).to have_received(:cancel)
    expect(client).to have_received(:finish)
    expect(MysqlQueryAudit.last).to have_attributes(success: false, error_message: be_present)
  end

  it "keeps JSON nulls in their original admin bind positions" do
    use_driver_double
    sign_in_as(admin)
    client = instance_double(PG::Connection, finish: nil, exec: nil, set_single_row_mode: nil)
    expect(PG).to receive(:connect).and_return(client)
    sql = "SELECT $1::text, $2::int, $3::boolean, $4::text"
    expect(client).to receive(:send_query_params).with(sql, [ nil, 42, false, nil ])
    row = instance_double(PG::Result, check: nil, ntuples: 1, getlength: 2, fields: %w[a b c d], values: [ [ nil, "42", "f", nil ] ], clear: nil)
    allow(client).to receive(:get_result).and_return(row, nil)
    post "#{path}/query", params: { mysql_query: { sql:, binds: [ nil, 42, false, nil ] } }, as: :json
    expect(response.parsed_body.fetch("rows")).to eq([ [ nil, "42", "f", nil ] ])
  end

  it "audits a coworker listing in one batch for exactly the authorized profiles" do
    actor = Coworkers::Coworker.create!(owner_user: admin, name: "Sam", handle: "sam-list",
      workspace_repo: "https://github.com/example/workspace.git")
    ids = [ profile.id ]
    profile.dup.update!(label: "Outside scope")
    server_context = { chat_session: chat, agent_actor: actor }
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    listing_cost = lambda do
      actor.permission_rules.update!(capability: "postgresql.read", approval_policy: "auto", scope: ids.dup, actor: admin)
      queries = []
      capture = ->(*args) { queries << args.last[:sql] unless args.last[:cached] }
      audits = MysqlQueryAudit.where(user: admin, agent_actor: actor, read_only: true, success: true,
        statement: "/* MCP tool call: postgresql_read */")
      previous = audits.ids
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        result = tool.call(server_context:, action: "connections")
        expect(result).not_to be_error
        expect(JSON.parse(result.content.first[:text]).fetch("connections").pluck("id")).to match_array(ids)
      end
      expect(audits.where.not(id: previous).pluck(:mysql_connection_id)).to match_array(ids)
      { reads: queries.grep(/FROM ["`]?mysql_connections\b/i).size,
        inserts: queries.grep(/INSERT INTO ["`]?mysql_query_audits\b/i).size }
    end

    one = listing_cost.call
    3.times { |i| ids << profile.dup.tap { |p| p.update!(label: "Reports #{i}") }.id }
    many = listing_cost.call
    expect(many[:reads]).to be <= one[:reads]
    expect(many[:inserts]).to be <= one[:inserts]
  end

  it "audits out-of-scope coworker reads against the granted profile on both MCP surfaces" do
    expect(PG).not_to receive(:connect)
    other = profile.dup
    other.update!(label: "Other")
    actor = Coworkers::Coworker.create!(owner_user: admin, name: "Sam", handle: "sam-pg",
      workspace_repo: "https://github.com/example/workspace.git")
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    Coworkers::Chat.create!(coworker: actor, chat_session: chat, role: "main")
    actor.permission_rules.update!(capability: "postgresql.read", approval_policy: "auto", scope: profile.id, actor: admin)
    job = Factories.job_with_run(repository: Factories.repository(user: admin), user: admin, issue_number: nil,
      kind: "coworker_task", origin: "coworkers", origin_id: actor.id.to_s, step_attrs: { kind: "coworker_run" })
    [ { chat_session: chat }, { run: job.runs.sole } ].each do |server_context|
      expect {
        expect(tool.call(server_context:, action: "query", profile_id: other.id, sql: "SELECT 'private'")).to be_error
      }.to change(MysqlQueryAudit, :count).by(1)
      expect(MysqlQueryAudit.last).to have_attributes(database_profile: profile, user: admin, agent_actor: actor,
        success: false, read_only: true, statement: "/* MCP tool call: postgresql_read */", error_message: be_present)
    end
  end

  it "continues a byte-limited preview from the first row that did not fit" do
    sign_in_as(admin)
    use_driver_double do |request|
      case request.fetch(:sql)
      when /information_schema.tables/i
        { fields: [ "table_name" ], rows: [ [ "items" ] ], truncated: false }
      when /information_schema.columns/i
        { fields: %w[column_name data_type], rows: [ %w[id integer] ], truncated: false }
      else
        CredentialStore::PostgresqlReader.read(**request)
      end
    end
    stub_const("CredentialStore::PostgresqlReader::MAX_BYTES", 4)
    client = instance_double(PG::Connection, finish: nil, exec: nil, cancel: nil, set_single_row_mode: nil)
    allow(PG).to receive(:connect).and_return(client)
    allow(client).to receive(:send_query_params) do |sql, binds|
      expect(binds).to be_empty
      offset = Integer(sql.match(/LIMIT 51 OFFSET (\d+)/i)[1])
      rows = %w[1 2 3].drop(offset).map do |id|
        instance_double(PG::Result, check: nil, ntuples: 1, getlength: 1, fields: [ "id" ], values: [ [ id ] ], clear: nil)
      end
      allow(client).to receive(:get_result).and_return(*rows, nil)
    end
    url = "#{path}/schema/public/tables/items/content"
    get url
    expect(response.parsed_body).to include("rows" => [ [ "1" ], [ "2" ] ], "row_count" => 2,
      "truncated" => true, "has_more" => true, "next_offset" => 2)
    get url, params: { page: 2, offset: response.parsed_body.fetch("next_offset") }
    expect(response.parsed_body).to include("rows" => [ [ "3" ] ], "has_more" => false)
    expect(client).to have_received(:cancel).once
  end

  it "fails closed when the server refuses the read-only transaction" do
    use_driver_double
    client = instance_double(PG::Connection, finish: nil)
    expect(PG).to receive(:connect).and_return(client)
    expect(client).to receive(:exec).with("BEGIN READ ONLY").and_raise(PG::Error, "hidden-password")
    expect(client).not_to receive(:send_query_params)
    result = tool.call(server_context: { chat_session: chat }, action: "query", profile_id: profile.id, sql: "SELECT 1")
    expect(result).to be_error
    expect(result.content.to_s).not_to include("hidden-password")
    expect(client).to have_received(:finish)
    expect(MysqlQueryAudit.last).to have_attributes(success: false, user: admin)
  end

  it "keeps password-dependent statement redaction confined to the audit" do
    use_driver_double { { fields: [ "id" ], rows: [ [ "1" ] ], truncated: false } }
    sql = "SELECT 1 AS id /* hidden-password */"
    responses = [ "hidden-password", "other-password" ].map do |password|
      credential.update!(payload: password)
      result = tool.call(server_context: { chat_session: chat }, action: "query", profile_id: profile.id, sql:)
      expect(result).not_to be_error
      JSON.parse(result.content.first[:text]).except("generated_at", "duration_ms")
    end

    expect(responses.first).to include("rows" => [ [ "1" ] ])
    expect(responses.first).not_to have_key("statement")
    expect(responses.last).to eq(responses.first)
    expect(MysqlQueryAudit.order(:id).last(2).map(&:statement)).to eq([ "SELECT 1 AS id /* [credential redacted] */", sql ])
  end

  it "cancels unfinished streams, closes the lease and keeps duplicate field names" do
    use_driver_double
    sign_in_as(admin)
    client = instance_double(PG::Connection, finish: nil, cancel: nil, set_single_row_mode: nil)
    expect(PG).to receive(:connect).and_return(client)
    expect(client).to receive(:exec).with("BEGIN READ ONLY").ordered
    expect(client).to receive(:send_query_params).with("SELECT $1, $2", [ true, 42 ]).ordered
    row = instance_double(PG::Result, check: nil, ntuples: 1, getlength: 2, fields: %w[x x], values: [ %w[t 42] ], clear: nil)
    allow(client).to receive(:get_result).and_return(row)
    result = tool.call(server_context: { chat_session: chat }, action: "query", profile_id: profile.id,
      sql: "SELECT $1, $2", binds: [ true, 42 ], limit: 1)
    expect(result.error?).to be(false), result.content.inspect
    expect(JSON.parse(result.content.first[:text])).to include("columns" => %w[x x], "rows" => [ %w[t 42] ], "truncated" => true)
    expect(client).to have_received(:cancel)
    expect(client).to have_received(:finish)
    expect(MysqlQueryAudit.last).to have_attributes(user: admin, success: true, read_only: true)
  end

  if ENV["BROWSER_PG_PORT"]
    it "browses two schemas on a real TLS server and enforces read-only transactions, limits and timeouts" do
      sign_in_as(admin)
      db = PG.connect(host: profile.host, port: profile.port, user: profile.username, dbname: profile.default_database, sslmode: "verify-full")
      names = [ "Sales #{SecureRandom.hex(4)}", "Other #{SecureRandom.hex(4)}" ]
      table = 'Line"Items'
      names.each_with_index do |name, index|
        qualified = "#{db.quote_ident(name)}.#{db.quote_ident(table)}"
        db.exec("CREATE SCHEMA #{db.quote_ident(name)}")
        db.exec("CREATE TABLE #{qualified} (id integer PRIMARY KEY, active boolean, \"Order.No\" text, parent int REFERENCES #{qualified}(id))")
        db.exec("INSERT INTO #{qualified} VALUES (1,true,'#{index}a'), (2,true,'#{index}b'), (3,false,'other')")
      end
      get "#{path}/schema"
      expect(response.parsed_body.fetch("databases").pluck("name")).to include(*names)
      names.each_with_index do |name, index|
        base = "#{path}/schema/#{ERB::Util.url_encode(name)}"
        detail = "#{base}/tables/#{ERB::Util.url_encode(table)}"
        get "#{base}/tables"
        expect(response.parsed_body.fetch("tables").pluck("name")).to eq([ table ])
        get detail
        expect(response.parsed_body.dig("indexes", "rows", 0, "columns")).to eq([ "id" ])
        expect(response.parsed_body.dig("foreign_keys", "rows")).to contain_exactly(
          *%w[incoming outgoing].map do |direction|
            include("direction" => direction, "from_table" => table, "from_column" => "parent", "to_table" => table, "to_column" => "id")
          end
        )
        q = Filters::QueryParam.encode({ "and" => [ { "field" => "active", "op" => "is_true" } ] })
        get "#{detail}/content", params: { q:, page: 2, per_page: 1 }
        expect(response.parsed_body.fetch("rows")).to eq([ [ "2", "t", "#{index}b", nil ] ])
        ref = "#{table}.Order.No"
        q = Filters::QueryParam.encode({ "and" => [ { "field" => ref, "op" => "equals", "value" => "#{index}a" } ] })
        get "#{base}/query_builder", params: { q:, spec: { table:, columns: [ ref ] }.to_json }
        expect(response.parsed_body.fetch("rows")).to eq([ [ "#{index}a" ] ])
        expect(MysqlQueryAudit.last.statement).to include("$1")
      end
      schema = db.quote_ident(names.first)
      target = "#{schema}.#{db.quote_ident(table)}"
      db.exec("CREATE FUNCTION #{schema}.mutate() RETURNS void LANGUAGE SQL AS $$ DELETE FROM #{target} $$")
      post "#{path}/query", params: { mysql_query: { sql: "SELECT #{schema}.mutate()" } }
      expect(response).to have_http_status(:bad_gateway)
      expect(db.exec("SELECT count(*) FROM #{target}").values).to eq([ [ "3" ] ])
      expect(MysqlQueryAudit.last.success).to be(false)

      post "#{path}/query", params: { mysql_query: { sql: "SELECT $1::text, $2::int, $3::boolean, $4::text", binds: [ "O'Brien", 17, false, nil ] } }, as: :json
      expect(response.parsed_body.fetch("rows")).to eq([ [ "O'Brien", "17", "f", nil ] ])
      expect(MysqlQueryAudit.last.statement).not_to include("O'Brien")
      run = Factories.job(user: admin, repository: Factories.repository(user: admin)).initial_run
      [ { chat_session: chat }, { run_id: run.id } ].each do |server_context|
        result = tool.call(server_context:, action: "query", profile_id: profile.id,
          sql: "SELECT current_setting('transaction_read_only'), $1::boolean, $2::int, $3::text FROM generate_series(1,600)",
          binds: [ true, 42, nil ], limit: 999)
        expect(result.error?).to be(false), result.content.inspect
        data = JSON.parse(result.content.first[:text])
        expect(data.fetch("rows").size).to eq(500)
        expect(data.fetch("rows").first).to eq([ "on", "t", "42", nil ])
        expect(MysqlQueryAudit.last).to have_attributes(user: admin, success: true, read_only: true)
      end
      post "#{path}/query", params: { mysql_query: { sql: "SELECT repeat('x', 1000001)", limit: 1 } }, as: :json
      expect(response).to have_http_status(:bad_gateway)
      expect(MysqlQueryAudit.last).to have_attributes(success: false, error_message: /row exceeds/)
      post "#{path}/query", params: { mysql_query: { sql: "EXPLAIN (FORMAT JSON) SELECT 1" } }
      expect(response.parsed_body.fetch("columns")).to eq([ "QUERY PLAN" ])
      post "#{path}/query", params: { mysql_query: { sql: "SELECT count(*) FROM generate_series(1,2000000000)" } }
      expect(response).to have_http_status(:bad_gateway)
      expect(MysqlQueryAudit.last).to have_attributes(success: false, error_message: /timed out|cancelled/)
    ensure
      names&.each { |name| db.exec("DROP SCHEMA IF EXISTS #{db.quote_ident(name)} CASCADE") }
      db&.finish
    end
  end
end
