require "mcp"

module MysqlDbBrowser
  class PostgresqlReadTool < MCP::Tool
    tool_name "postgresql_read"
    description "Read PostgreSQL through DB Browser. List connections first, then schemas, tables or a table description. " \
      "Query accepts one SELECT or non-executing EXPLAIN, with optional scalar binds for $1, $2, etc. " \
      "Writes, locks, EXPLAIN ANALYZE and switching databases are unsupported."

    input_schema(
      type: "object", required: [ "action" ], additionalProperties: false,
      properties: {
        action: { type: "string", enum: %w[connections schemas tables describe query] },
        profile_id: { type: "integer", minimum: 1 }, schema: { type: "string" }, table: { type: "string" },
        sql: { type: "string" }, binds: { type: "array", items: { type: %w[string number boolean null] } },
        limit: { type: "integer", minimum: 1, maximum: QueryExecutor::MAX_LIMIT }
      }
    )

    def self.service(context)
      Syrus::Host::DatabaseProfiles.connections(context:, consumer: "postgresql.read")
    end

    def self.call(server_context:, action:, profile_id: nil, schema: nil, table: nil, sql: nil, binds: [], limit: 100)
      Syrus::Host::McpTools.with_database_connection do
        context = Syrus::Host::ToolContext.from_server_context(server_context)
        access = service(context)
        if action == "connections"
          profiles = Array(access&.list)
          if context.agent_actor
            profiles.each do |profile|
              QueryAudit.record_tool_call!(connection: profile, user: context.user, actor: context.agent_actor, tool_name:, success: true)
            end
          end
          payload = { connections: profiles.map(&:to_h) }
        else
          profile = access&.find_for_agent!(profile_id)
          raise AgenticAccess::ConnectionNotFound unless profile

          options = { context:, tool_name: "postgresql.read" }
          inspector = SchemaInspector.new(profile, **options)
          payload = {
            "schemas" => -> { inspector.databases },
            "tables" => -> { inspector.tables(schema) },
            "describe" => -> { inspector.table(schema, table) },
            "query" => -> { PostgresqlExecutor.new(profile, **options).execute(sql, user: context.user, binds:, limit:) }
          }.fetch(action).call
        end
        MCP::Tool::Response.new([ { type: "text", text: JSON.pretty_generate(payload) } ])
      end
    rescue QueryExecutor::WriteNotAllowed, QueryExecutor::BlankStatement, QueryExecutor::Unavailable => e
      MCP::Tool::Response.new([ { type: "text", text: e.message } ], error: true)
    rescue StandardError
      MCP::Tool::Response.new([ { type: "text", text: "PostgreSQL read unavailable" } ], error: true)
    end
  end
end
