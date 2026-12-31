require "rails_helper"

RSpec.describe MysqlDbBrowser::ChatToolSet do
  let(:chat_session) { ChatSession.create!(user: Factories.user) }

  it "is unavailable when the plugin is disabled" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: false)
    Factories.mysql_connection(agentic_access_enabled: true)

    queries = []
    capture = ->(*args) { queries << args.last[:sql] }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      expect(described_class.available_for?(chat_session, tier: :essential)).to be(false)
      expect(described_class.tool_definitions.pluck(:name)).not_to include("postgresql_read")
    end
    expect(queries.grep(/FROM ["`]?mysql_connections\b/i)).to be_empty
  end

  it "is available when connections exist so agents can inspect safe access metadata" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Factories.mysql_connection(agentic_access_enabled: false)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(true)
  end

  it "is unavailable when no connection has been configured" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(false)
  end

  it "is available once at least one connection exists" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Factories.mysql_connection(agentic_access_enabled: true)

    expect(described_class.available_for?(chat_session, tier: :essential)).to be(true)
    expect(described_class.available_for?(chat_session, tier: :deferred)).to be(true)
  end

  it "is unavailable for tiers outside essential/deferred" do
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Factories.mysql_connection(agentic_access_enabled: true)

    expect(described_class.available_for?(chat_session, tier: :evaluator)).to be(false)
  end

  it "exposes the schema-browse and query-execution tools" do
    tools = described_class.tool_definitions(tier: :essential)

    expect(tools.map { |tool| tool.fetch(:name) }).to include(
      "mysql_db_browser_list_connections",
      "mysql_db_browser_list_databases",
      "mysql_db_browser_list_tables",
      "mysql_db_browser_describe_table",
      "mysql_db_browser_execute_query"
    )
    expect(tools.find { |tool| tool.fetch(:name) == "mysql_db_browser_list_databases" }.fetch(:description)).to include("mysql_db_browser_list_connections")
    expect(tools.find { |tool| tool.fetch(:name) == "mysql_db_browser_execute_query" }.dig(:input_schema, :required)).to eq([ "mysql_connection_id", "sql" ])
    expect(tools).to all(include(coworker_safe: true, capability: "mysql.read"))
    expect(tools).to all(include(capability_descriptor: be_a(Permissions::CapabilityDescriptor)))
    expect(tools.find { |tool| tool.fetch(:name) == "mysql_db_browser_execute_query" }
      .fetch(:capability_descriptor).operation).to eq("mysql.query/execute@v1")
    expect(described_class.coworker_grants).to include(include(name: "mysql.read", default_policy: "confirm", maximum_policy: "auto"))
  end

  it "advertises requestable MySQL tools without treating legacy grants as authority" do
    owner = Factories.user(admin: true)
    connection = Factories.mysql_connection(agentic_access_enabled: true)
    MysqlDbBrowser::CredentialMaterial.store!(connection, "secret", user: owner, scope_type: "user", scope_id: owner.id)
    coworker = Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-tools",
      workspace_repo: "https://github.com/example/workspace.git")
    chat = ChatSession.create!(user: owner)
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    PluginRecord.find_by!(name: "coworkers").update!(enabled: true)
    PluginRecord.find_by!(name: "mysql_db_browser").update!(enabled: true)
    Syrus::PluginRegistry.clear_plugin_record_cache!

    requestable = Mcp::Sidecar.mcp_tools_for(described_class, tier: :essential, chat_session: chat, policy: :coworker)
    expect(requestable.map { |tool| McpToolRegistry.tool_name_for(tool) }).to include(
      "mysql_db_browser_list_connections", "mysql_db_browser_list_databases",
      "mysql_db_browser_list_tables", "mysql_db_browser_describe_table", "mysql_db_browser_execute_query"
    )

    grant = coworker.grants.create!(capability: "mysql.read", approval_policy: "confirm", scope: connection.id)
    tools = Mcp::Sidecar.mcp_tools_for(described_class, tier: :essential, chat_session: chat, policy: :coworker)
    expect(tools.map { |tool| McpToolRegistry.tool_name_for(tool) }).to include(
        "mysql_db_browser_list_connections", "mysql_db_browser_list_databases",
        "mysql_db_browser_list_tables", "mysql_db_browser_describe_table", "mysql_db_browser_execute_query"
      )

    # A legacy grant row is not authority: the query is not run, and -- as in
    # any chat -- the coworker is asked about it instead of being refused.
    query_tool = tools.find { |tool| McpToolRegistry.tool_name_for(tool) == "mysql_db_browser_execute_query" }
    result = query_tool.call(mysql_connection_id: connection.id, sql: "SELECT 1", server_context: { chat_session: chat })
    pending_id = JSON.parse(result.content.first[:text]).fetch("pending_action_id")
    expect(chat.pending_actions.sole.id).to eq(pending_id)

    grant.update!(approval_policy: "auto")
    expect(JSON.parse(query_tool.call(mysql_connection_id: connection.id, sql: "SELECT 1",
      server_context: { chat_session: chat }).content.first[:text])).not_to include("rows")
    expect(chat.pending_actions.sole.id).to eq(pending_id)
  end

  it "dispatches string-keyed params without revealing an unusable legacy connection" do
    disabled = Factories.mysql_connection(agentic_access_enabled: false)

    response = described_class.new.handle("mysql_db_browser_list_databases", { "mysql_connection_id" => disabled.id }, {})

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("was not found")
  end

  it "reports unknown tool names without dispatching" do
    response = described_class.new.handle("nonexistent_tool", {}, {})

    expect(response.error?).to be(true)
    expect(response.content.first[:text]).to include("Unknown MySQL DB Browser tool")
  end
end
