require "rails_helper"
require "pg"

RSpec.describe "PostgreSQL browser", type: :request do
  let(:user) { Factories.user(admin: true) }
  let(:context) { McpToolContext.new(surface: :admin, role: nil, user:) }
  let(:credential) do
    CredentialStore::Credential.create!(name: "warehouse", created_by: user, scope_type: "user", scope_id: user.id,
      credential_type: "credential_store.postgresql_connection", payload: ENV.fetch("BROWSER_PG_PASSWORD", "fixture-secret"),
      allowed_surfaces: %w[admin chat workflow], allowed_tools: %w[postgresql.admin postgresql.read],
      target_constraints: { "allowed_hosts" => [ "127.0.0.1" ] })
  end
  let!(:profile) do
    DatabaseProfile.create!(label: "Warehouse", engine: "postgresql", host: "127.0.0.1",
      port: ENV.fetch("BROWSER_PG_PORT", 5432), username: ENV.fetch("BROWSER_PG_USER", "rails"),
      default_database: "postgres", tls_mode: "verify_full", agentic_access_enabled: true, allow_writes: true,
      credential_store_credential_id: credential.id)
  end
  let(:executor) { MysqlDbBrowser::Dialect.for(profile).executor.new(profile, context:) }
  let(:base) { "/api/v1/app/admin/mysql_connections/#{profile.id}" }
  let(:chat) { { chat_session: ChatSession.create!(user:) } }
  let(:run) { { run_id: Factories.job(user:, repository: Factories.repository(user:)).initial_run.id } }
  let(:tool) { "db_browser_postgresql_read" }

  before do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!
    sign_in_as(user)
  end

  it "rejects mutations, unsafe diagnostics, locks and stacked statements before connecting and audits each rejection" do
    expect(PG).not_to receive(:connect)
    [ "SELECT * FROM ts_stat($1)", "SELECT ts_rewrite('word'::tsquery, $1)",
      "DELETE FROM x", "SELECT 1 INTO x", "EXPLAIN UPDATE x SET a=1", "EXPLAIN (ANALYZE TRUE) SELECT 1",
      "WITH d AS (DELETE FROM x RETURNING *) SELECT * FROM d", "SELECT 1; COMMIT", "SELECT * FROM x FOR KEY SHARE",
      'SELECT pg_catalog."pg_advisory_lock"(1)', "SELECT set_config('statement_timeout','0',false)", "COPY x TO STDOUT" ].each do |sql|
      expect { executor.execute(sql, user:) }.to raise_error(MysqlDbBrowser::QueryExecutor::WriteNotAllowed)
        .and change(MysqlQueryAudit, :count).by(1)
      expect(MysqlQueryAudit.last).to have_attributes(database_profile: profile, success: false, user:)
    end
  end

  it "rejects literal and bound SQL in XML query functions before connecting on all surfaces" do
    expect(PG).not_to receive(:connect)
    %w[query_to_xml query_to_xmlschema query_to_xml_and_xmlschema].each do |function|
      [ [ "'SELECT 1'", [] ], [ "$1", [ "SELECT 1" ] ] ].each do |argument, binds|
        sql = %(SELECT (SELECT pg_catalog."#{function}"(#{argument}, true, false, '')))
        expect do
          post "#{base}/query", params: { mysql_query: { sql:, binds: } }, as: :json
          expect(response).to have_http_status(:forbidden)
          [ [ MysqlDbBrowser::ChatToolSet, chat ], [ MysqlDbBrowser::WorkflowToolSet, run ] ].each do |set, server|
            result = set.new.handle(tool, { operation: "query", profile_id: profile.id, sql:, binds: }, server)
            expect(result.error?).to be(true)
          end
        end.to change { MysqlQueryAudit.where(mysql_connection_id: profile.id, user:, success: false).count }.by(3)
      end
    end
  end

  it "audits all visible profiles in one insert with no per-profile lookups" do
    coworker = Coworkers::Coworker.create!(owner_user: user, name: "Maya", handle: "maya-pg",
      workspace_repo: Factories.repository(user:).remote_url)
    ids = [ profile.id ] + 3.times.map { |i| profile.dup.tap { |copy| copy.update!(label: "Reports #{i}") }.id }
    profile.dup.update!(label: "Outside grant")
    caller_context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user:, agent_actor: coworker,
      permission_authorization: { tool_name: tool }, granted_capabilities: [ "postgresql.read" ],
      capability_scopes: { "postgresql.read" => ids })
    allow(McpToolContext).to receive(:from_server_context).and_return(caller_context)
    queries = []
    callback = lambda do |*args|
      payload = args.last
      queries << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached]
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      result = MysqlDbBrowser::PostgresqlReadTool.call(server_context: chat, operation: "profiles")
      expect(JSON.parse(result.content.first[:text]).fetch("profiles").pluck("id")).to match_array(ids)
    end
    expect(queries.grep(/SELECT .*FROM .mysql_connections./i).size).to eq(1)
    expect(queries.grep(/(?:INSERT INTO|UPDATE) .mysql_query_audits./i).size).to eq(1)
    expect(MysqlQueryAudit.where(user:, agent_actor: coworker, statement: "/* MCP tool call: #{tool} */",
      read_only: true, success: true, duration_ms: 0).pluck(:mysql_connection_id)).to match_array(ids)
  end

  it "separates profile discovery, permission descriptors and credential scopes from MySQL" do
    get "/api/v1/app/admin/mysql_connections"
    expect(response.parsed_body["postgresql_connections"].first).to include("id" => profile.id, "allow_writes" => false)
    expect(response.body).not_to include("credential_store_credential_id", "fixture-secret")
    expect(response.parsed_body["mysql_connections"]).to be_empty
    expect(MysqlDbBrowser::WorkflowToolSet.available_for?(nil)).to be(true)
    definition = MysqlDbBrowser::ChatToolSet.tool_definitions.find { |entry| entry[:name] == tool }
    descriptor = definition.fetch(:capability_descriptor)
    expect(descriptor.redact(sql: "SELECT $1", binds: [ "secret" ])).to eq({})
    expect(descriptor.operation).to eq("postgresql.browser/read@v1")
    expect(PG).not_to receive(:connect)
    credential.update!(allowed_tools: [ "postgresql.admin" ])
    expect(MysqlDbBrowser::ChatToolSet.new.handle(tool, { operation: "schemas", profile_id: profile.id }, chat).error?).to be(true)
    credential.update!(allowed_tools: [ "postgresql.read" ])
    post "#{base}/query", params: { mysql_query: { sql: "SELECT 1" } }
    expect(response).to have_http_status(:bad_gateway)
    profile.update!(agentic_access_enabled: false)
    expect(MysqlDbBrowser::WorkflowToolSet.new.handle(tool, { operation: "schemas", profile_id: profile.id }, run).error?).to be(true)
  end

  it "streams duplicate column names, limits values, cancels excess rows and redacts credentials" do
    client = instance_double(PG::Connection, finish: nil, set_single_row_mode: nil)
    expect(PG).to receive(:connect).and_return(client)
    expect(client).to receive(:exec).with("BEGIN READ ONLY").ordered
    expect(client).to receive(:exec).with("SHOW transaction_read_only").ordered.and_return(double(getvalue: "on"))
    sql = "WITH sample AS (SELECT $1::text) SELECT 'fixture-secret' AS x, $1 AS x"
    expect(client).to receive(:send_query_params).with(sql, [ "bind-value" ]).ordered
    result = instance_double(PG::Result, check: nil, fields: %w[x x], ntuples: 1,
      values: [ [ "fixture-secret", "x" * 3000 ] ], clear: nil)
    expect(client).to receive(:get_result).twice.and_return(result)
    expect(client).to receive(:cancel)
    credential.update!(payload: "fixture-secret")
    payload = executor.execute(sql, user:, binds: [ "bind-value" ], limit: 1)
    expect(payload).to include(columns: %w[x x], row_count: 1, truncated: true)
    expect(payload[:rows].first.last).to eq("x" * 2000 + "…")
    expect(payload.to_json).not_to include("fixture-secret")
    expect(MysqlQueryAudit.last.statement).not_to include("fixture-secret", "bind-value")
    expect(client).to have_received(:finish)
  end

  it "preserves the schema, table and column segments of quoted builder references" do
    compiler = MysqlDbBrowser::QueryBuilderCompiler.new(dialect: MysqlDbBrowser::Dialect.for(profile),
      database: 'A"B', base_table: "Order.log", base_columns: [ { name: 'Key."Id' } ],
      spec: { columns: [ 'Order.log.Key."Id' ] })
    expect(compiler.sql).to eq('SELECT "A""B"."Order.log"."Key.""Id" FROM "A""B"."Order.log" LIMIT 100')
  end

  it "requests permission before chat execution and rejects writes on both agent surfaces" do
    expect(PG).not_to receive(:connect)
    args = { operation: "query", profile_id: profile.id, sql: "SELECT 1" }
    tools = Mcp::Sidecar.mcp_tools_for(MysqlDbBrowser::ChatToolSet, tier: :essential, chat_session: chat.fetch(:chat_session))
    wrapped = tools.find { |entry| McpToolRegistry.tool_name_for(entry) == tool }
    pending = wrapped.call(**args, server_context: chat)
    expect(JSON.parse(pending.content.first[:text])).to include("pending_action_id" => be_present)
    [ [ MysqlDbBrowser::ChatToolSet, chat ], [ MysqlDbBrowser::WorkflowToolSet, run ] ].each do |set, server|
      response = set.new.handle(tool, args.merge(sql: "DELETE FROM orders"), server)
      expect(response.error?).to be(true)
      expect(MysqlQueryAudit.last).to have_attributes(database_profile: profile, user:, success: false)
    end
  end

  it "checks both tool identity and profile scope before revealing a profile" do
    context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user:,
      permission_authorization: { tool_name: tool }, granted_capabilities: [ "postgresql.read" ],
      capability_scopes: { "postgresql.read" => profile.id })
    service = Syrus::Host::DatabaseProfiles.connections(context:, consumer: "postgresql.read")
    expect(service.find_for_agent!(profile.id).allow_writes).to be(false)
    expect(service.find_for_agent!(profile.id + 1)).to be_nil
    expect(CredentialStore::CredentialAccessEvent.last.result).to eq("denied")
    expect(Syrus::Host::DatabaseProfiles.connections(context:, consumer: "mysql_db_browser_execute_query").list).to be_empty
    descriptor = MysqlDbBrowser::PermissionProvider.capability_descriptor("postgresql.browser/read@v1")
    expect(descriptor.resource_scope.compare({ profile_id: 1 }, { profile_id: 2 }, context: {}).value).to eq(:disjoint)
    expect(MysqlDbBrowser::ChatToolSet.coworker_grants.last.fetch(:scope_options_callback).call(user:)).to eq([ profile.id ])
  end

  it "audits out-of-scope coworker requests against the granted profile on both surfaces" do
    coworker = Coworkers::Coworker.create!(owner_user: user, name: "Maya", handle: "maya-pg",
      workspace_repo: Factories.repository(user:).remote_url)
    denied = profile.dup
    denied.update!(label: "Outside grant")
    expect(PG).not_to receive(:connect)
    [ [ MysqlDbBrowser::ChatToolSet, chat, :chat, AgentRole::COWORKER_CHAT ],
      [ MysqlDbBrowser::WorkflowToolSet, run, :run, AgentRole::COWORKER ] ].each do |set, server, surface, role|
      caller_context = McpToolContext.new(surface:, role:, user:, agent_actor: coworker,
        permission_authorization: { tool_name: tool }, granted_capabilities: [ "postgresql.read" ],
        capability_scopes: { "postgresql.read" => profile.id })
      allow(McpToolContext).to receive(:from_server_context).and_return(caller_context)
      expect do
        result = set.new.handle(tool, { operation: "query", profile_id: denied.id, sql: "SELECT 1" }, server)
        expect(result.error?).to be(true)
      end.to change(MysqlQueryAudit, :count).by(1)
      expect(MysqlQueryAudit.last).to have_attributes(database_profile: profile, user:, agent_actor: coworker,
        statement: "/* MCP tool call: #{tool} */", read_only: true, success: false)
      expect(CredentialStore::CredentialAccessEvent.last.result).to eq("denied")
    end
  end

  it "observes a separate cancellation request after a cached miss" do
    query_id = SecureRandom.uuid
    client = instance_double(PG::Connection, finish: nil, set_single_row_mode: nil, send_query_params: nil)
    allow(PG).to receive(:connect).and_return(client)
    allow(client).to receive(:exec).and_return(double(getvalue: "on"))
    expect(client).to receive(:cancel)
    # Exercise Solid Cache's request-local strategy over a shared backend
    # without requiring the production cache database in the test suite.
    Dir.mktmpdir do |dir|
      reader = ActiveSupport::Cache::FileStore.new(dir)
      reader.extend(ActiveSupport::Cache::Strategy::LocalCache)
      writer = ActiveSupport::Cache::FileStore.new(dir)
      allow(Rails).to receive(:cache).and_return(reader)
      polls = 0
      expect(client).to receive(:block).with(0.2).twice do
        polls += 1
        if polls == 2
          allow(Rails).to receive(:cache).and_return(writer)
          post "#{base}/query/cancel", params: { query_id: }, as: :json
          expect(response.parsed_body).to include("requested" => true)
          allow(Rails).to receive(:cache).and_return(reader)
        end
        false
      end
      reader.with_local_cache do
        expect { executor.execute("SELECT 1", user:, query_id:) }
          .to raise_error(MysqlDbBrowser::QueryExecutor::Unavailable, /cancelled/)
      end
      expect(MysqlQueryAudit.last.success).to be(false)
    end
  end

  it "keeps a single very wide row within the result budget and preserves the next page" do
    stub_const("MysqlDbBrowser::QueryExecutor::MAX_RESULT_BYTES", 100)
    client = instance_double(PG::Connection, finish: nil, set_single_row_mode: nil, send_query_params: nil, cancel: nil)
    allow(PG).to receive(:connect).and_return(client)
    allow(client).to receive(:exec).and_return(double(getvalue: "on"))
    row = instance_double(PG::Result, check: nil, fields: %w[id note], ntuples: 1, values: [ [ "1", "x" * 120 ] ], clear: nil)
    allow(client).to receive(:get_result).and_return(row, row, nil)
    allow_any_instance_of(MysqlDbBrowser::PostgresqlInspector).to receive(:table).and_return(
      columns: { available: true, rows: [ { name: "id" }, { name: "note" } ] })
    get "#{base}/schema/public/tables/items/content"
    expect(response.parsed_body).to include("per_page" => 1, "has_more" => true, "rows" => [ [ "1", "x" * 47 + "…" ] ])
  end

  it "does not send SQL if the server refuses the read-only transaction" do
    client = instance_double(PG::Connection, finish: nil)
    expect(PG).to receive(:connect).and_return(client)
    expect(client).to receive(:exec).with("BEGIN READ ONLY").and_raise(PG::Error)
    expect(client).not_to receive(:send_query_params)
    expect { executor.execute("SELECT 1", user:) }.to raise_error(MysqlDbBrowser::QueryExecutor::Unavailable)
    expect(client).to have_received(:finish)
    expect(MysqlQueryAudit.last.success).to be(false)
  end

  # Opt in with disposable loopback servers. The PostgreSQL fixture uses
  # verified TLS (PGSSLROOTCERT), including for the browser connection.
  if ENV["BROWSER_PG_PORT"]
    it "reads quoted relations, pages, binds filters, describes keys and cancels expensive reads" do
      db = PG.connect(host: profile.host, port: profile.port, dbname: profile.default_database,
        user: profile.username, password: credential.payload, sslmode: "verify-full")
      schemas = Array.new(2) { "reports_#{SecureRandom.hex(5)}" }
      schemas.each_with_index do |schema, i|
        db.exec(<<~SQL)
          CREATE SCHEMA "#{schema}";
          CREATE TABLE "#{schema}"."Order""s" ("Id" int PRIMARY KEY, "is.ok" boolean, note text);
          CREATE TABLE "#{schema}".items (parent int REFERENCES "#{schema}"."Order""s");
          INSERT INTO "#{schema}"."Order""s" VALUES (#{i}, true, 'a%b'), (9, false, 'other');
        SQL
      end
      schema = schemas.last
      profile.update!(default_schema: schemas.first)
      inspector = MysqlDbBrowser::PostgresqlInspector.new(profile, context:)
      expect(inspector.databases[:databases].pluck(:name)).to include(*schemas)
      expect(inspector.tables(schema)[:tables].pluck(:name)).to include('Order"s')
      detail = inspector.table(schema, 'Order"s')
      expect(detail.dig(:foreign_keys, :rows, 0, :from_table)).to eq("items")
      expect(detail.dig(:indexes, :rows, 0, :columns)).to eq([ "Id" ])
      path = "#{base}/schema/#{schema}/tables/Order%22s/content"
      get path, params: { per_page: 1 }
      expect(response.parsed_body).to include("has_more" => true, "rows" => [ [ "1", "t", "a%b" ] ])
      get path, params: { per_page: 1, page: 2 }
      expect(response.parsed_body["rows"].first.first).to eq("9")
      fields = (1..20).map { |n| "repeat('x', 2100) AS c#{n}" }
      db.exec(%(CREATE VIEW "#{schema}".wide AS SELECT id, #{fields.join(", ")} FROM generate_series(1, 40) id))
      wide_path = "#{base}/schema/#{schema}/tables/wide/content"
      get wide_path
      first = response.parsed_body
      expect(first.fetch("has_more")).to be(true)
      expect(first.fetch("per_page")).to eq(first.fetch("rows").size)
      get wide_path, params: { page: 2 }
      expect(response.parsed_body.fetch("has_more")).to be(false)
      expect((first.fetch("rows") + response.parsed_body.fetch("rows")).map(&:first)).to eq((1..40).map(&:to_s))
      q = Filters::QueryParam.encode({ "and" => [ { "field" => "is.ok", "op" => "is_true" },
        { "field" => "note", "op" => "contains", "value" => "%" } ] })
      get path, params: { q: }
      expect(response.parsed_body["rows"]).to eq([ [ "1", "t", "a%b" ] ])
      get "#{base}/schema/#{schema}/query_builder", params: { spec: { table: 'Order"s', columns: [ 'Order"s.Id' ] }.to_json,
        q: Filters::QueryParam.encode({ "and" => [ { "field" => 'Order"s.Id', "op" => "equals", "value" => 1 } ] }) }
      expect(response.parsed_body["rows"]).to eq([ [ "1" ] ])
      post "#{base}/query", params: { mysql_query: { sql: "SELECT $1 + $2, $3 IS TRUE", binds: [ 2, 3, true ],
        query_id: SecureRandom.uuid } }, as: :json
      expect(response.parsed_body["rows"]).to eq([ [ "5", "t" ] ])
      join_spec = { table: 'Order"s', join: { table: "items", from_column: 'Order"s.Id', to_column: "items.parent" },
        aggregations: [ { function: "count", column: "*", alias: "Order.count" } ] }
      get "#{base}/schema/#{schema}/query_builder", params: { spec: join_spec.to_json }
      expect(response.parsed_body).to include("columns" => [ "Order.count" ], "rows" => [ [ "2" ] ])
      expect(executor.execute("EXPLAIN SELECT 1", user:)[:columns]).to eq([ "QUERY PLAN" ])
      expect(executor.execute("SELECT generate_series(1, 999999)", limit: 2, user:)).to include(row_count: 2, truncated: true)
      [ [ MysqlDbBrowser::ChatToolSet, chat ], [ MysqlDbBrowser::WorkflowToolSet, run ] ].each do |set, server|
        result = set.new.handle(tool, { operation: "query", profile_id: profile.id,
          sql: "SELECT current_setting('transaction_read_only'), $1::boolean, $2::bigint, $3::text, $4::text",
          binds: [ false, 12, nil, "O'Reilly" ] }, server)
        expect(result.error?).to be(false), result.content.inspect
        expect(JSON.parse(result.content.first[:text])["rows"]).to eq([ [ "on", "f", "12", nil, "O'Reilly" ] ])
        expect(MysqlQueryAudit.last).to have_attributes(user:, success: true, database_profile: profile)
      end
      db.exec(%(CREATE FUNCTION "#{schema}".mutate() RETURNS void LANGUAGE SQL AS 'DELETE FROM "#{schema}".items'))
      expect { executor.execute(%(SELECT "#{schema}".mutate()), user:) }.to raise_error(MysqlDbBrowser::QueryExecutor::Unavailable)
      expect(MysqlQueryAudit.last.success).to be(false)
      # A sleeping fixture routine exercises cancellation without materializing
      # a large intermediate result or depending on the server's CPU speed.
      db.exec(%(CREATE FUNCTION "#{schema}".slow_read() RETURNS void LANGUAGE SQL AS 'SELECT pg_catalog.pg_sleep(15)'))
      slow_sql = %(SELECT "#{schema}".slow_read())
      cache = ActiveSupport::Cache::MemoryStore.new
      allow(Rails).to receive(:cache).and_return(cache)
      query_id = SecureRandom.uuid
      post "#{base}/query/cancel", params: { query_id: }, as: :json
      expect(response.parsed_body).to include("requested" => true)
      expect_any_instance_of(PG::Connection).to receive(:cancel).and_call_original
      expect { executor.execute(slow_sql, user:, query_id:) }
        .to raise_error(MysqlDbBrowser::QueryExecutor::Unavailable, /cancelled/)
      expect(MysqlQueryAudit.last.success).to be(false)
      allow_any_instance_of(PG::Connection).to receive(:cancel).and_call_original
      expect { executor.execute(slow_sql, user:) }
        .to raise_error(MysqlDbBrowser::QueryExecutor::Unavailable, /timed out/)
    ensure
      schemas&.each { |name| db.exec(%(DROP SCHEMA "#{name}" CASCADE)) }
      db&.finish
    end
  end

  if ENV["BROWSER_MYSQL_PORT"]
    it "keeps MySQL database qualification, streaming limits and read-only enforcement" do
      connection = Factories.mysql_connection(port: ENV.fetch("BROWSER_MYSQL_PORT"), username: ENV.fetch("BROWSER_MYSQL_USER", "root"),
        password: ENV["BROWSER_MYSQL_PASSWORD"])
      db = Mysql2::Client.new(host: connection.host, port: connection.port, username: connection.username, password: connection.password)
      names = Array.new(2) { "reports_#{SecureRandom.hex(5)}" }
      names.each_with_index do |name, i|
        db.query("CREATE DATABASE #{name}")
        db.query("CREATE TABLE #{name}.items (id int PRIMARY KEY)")
        db.query("INSERT INTO #{name}.items VALUES (#{i}),(9)")
      end
      get "/api/v1/app/admin/mysql_connections/#{connection.id}/schema/#{names.first}/tables/items/content", params: { per_page: 1 }
      expect(response.parsed_body).to include("rows" => [ [ 0 ] ], "has_more" => true)
      reader = MysqlDbBrowser::Dialect.for(connection).executor.new(connection, context:)
      expect(reader.execute("SELECT id FROM #{names.last}.items ORDER BY id", user:, limit: 1)).to include(rows: [ [ 1 ] ], truncated: true)
      expect { reader.execute("DELETE FROM #{names.first}.items", user:) }.to raise_error(MysqlDbBrowser::QueryExecutor::WriteNotAllowed)
      slow = reader.execute("SELECT COUNT(*) FROM information_schema.columns a CROSS JOIN information_schema.columns b CROSS JOIN information_schema.columns c", user:)
      expect(slow).to include(available: false)
      expect(slow.dig(:error, :message)).to match(/timeout|timed out|execution time|interrupted|Lost connection/i)
      expect(MysqlQueryAudit.last.success).to be(false)
    ensure
      names&.each { |name| db.query("DROP DATABASE #{name}") }
      db&.close
    end
  end
end
