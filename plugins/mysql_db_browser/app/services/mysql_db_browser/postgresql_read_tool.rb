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
            Syrus::Host::MysqlQueryAudit.record_listing!(profiles:, user: context.user, actor: context.agent_actor, tool_name:)
          end
          payload = { connections: profiles.map(&:to_h) }
        else
          profile = access&.find_for_agent!(profile_id)
          unless profile
            audit_refusal(context, access)
            raise AgenticAccess::ConnectionNotFound
          end

          options = { context:, tool_name: "postgresql.read" }
          inspector = SchemaInspector.new(profile, **options)
          payload = {
            "schemas" => -> { inspector.databases },
            "tables" => -> { inspector.tables(schema) },
            "describe" => -> { inspector.table(schema, table) },
            "query" => lambda {
              # Audit redaction depends on the leased password. Never echo its matches to agents.
              PostgresqlExecutor.new(profile, **options).execute(sql, user: context.user, binds:, limit:).except(:statement)
            }
          }.fetch(action).call
        end
        MCP::Tool::Response.new([ { type: "text", text: JSON.pretty_generate(payload) } ])
      end
    rescue QueryExecutor::WriteNotAllowed, QueryExecutor::BlankStatement, QueryExecutor::Unavailable => e
      MCP::Tool::Response.new([ { type: "text", text: e.message } ], error: true)
    rescue StandardError
      MCP::Tool::Response.new([ { type: "text", text: "PostgreSQL read unavailable" } ], error: true)
    end

    def self.audit_refusal(context, access)
      return unless context.agent_actor

      # Attribute the refusal to the grant, never to an untrusted target ID.
      scope = Array(context.capability_scopes["postgresql.read"]).map(&:to_s)
      return if scope.empty?

      granted = access&.list&.find { |candidate| scope.include?(candidate.id.to_s) }
      return unless granted

      QueryAudit.record_tool_call!(connection: granted, user: context.user, actor: context.agent_actor,
        tool_name:, success: false, error_message: "Rejected: PostgreSQL profile unavailable or outside the coworker grant scope.")
    end
    private_class_method :audit_refusal
  end
end
