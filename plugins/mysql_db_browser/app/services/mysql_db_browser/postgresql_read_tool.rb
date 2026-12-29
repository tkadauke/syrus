require "mcp"

module MysqlDbBrowser
  class PostgresqlReadTool < MCP::Tool
    tool_name "db_browser_postgresql_read"
    description "List authorized PostgreSQL profiles, schemas or tables, describe a table, or run a bounded SELECT or plain EXPLAIN SELECT. " \
      "Use exact schema and table names. Queries accept $1, $2, … scalar binds. Writes, locks and EXPLAIN ANALYZE are unsupported."
    input_schema(
      type: "object", required: [ "operation" ], additionalProperties: false,
      properties: {
        operation: { type: "string", enum: %w[profiles schemas tables describe query] },
        profile_id: { type: "integer", description: "Required except for profiles." },
        schema: { type: "string", description: "Required for tables and describe." },
        table: { type: "string", description: "Required for describe." },
        sql: { type: "string" },
        binds: { type: "array", items: { type: %w[string number boolean null] } },
        limit: { type: "integer", minimum: 1, maximum: QueryExecutor::MAX_LIMIT }
      }
    )

    def self.authorized_profile!(service, context, profile_id)
      profile = service.find_for_agent!(profile_id)
      return profile if profile

      if context.role.in?([ Syrus::Host::AgentRole::COWORKER_CHAT, Syrus::Host::AgentRole::COWORKER ])
        # Attribute a refusal only to an authorized grant, never the requested target.
        scope = Array(context.capability_scopes["postgresql.read"]).map(&:to_s)
        granted = service.list.find { |profile| scope.include?(profile.id.to_s) } if scope.any?
        if granted
          QueryAudit.record_tool_call!(connection: granted, user: context.user, actor: context.agent_actor,
            tool_name:, success: false, error_message: "Rejected: PostgreSQL profile unavailable or outside the coworker grant scope.")
        end
      end
      raise AgenticAccess::ConnectionNotFound
    end
    private_class_method :authorized_profile!

    def self.call(server_context:, operation:, profile_id: nil, schema: nil, table: nil, sql: nil, binds: [], limit: QueryExecutor::DEFAULT_LIMIT)
      Syrus::Host::McpTools.with_database_connection do
        context = Syrus::Host::ToolContext.from_server_context(server_context)
        service = Syrus::Host::DatabaseProfiles.connections(context:, consumer: "postgresql.read")
        raise AgenticAccess::ConnectionNotFound unless service && MysqlDbBrowser.enabled?

        if operation == "profiles"
          profiles = service.list
          profiles.each do |profile|
            QueryAudit.record_tool_call!(connection: profile, user: context.user, actor: context.agent_actor, tool_name:, success: true)
          end
          payload = { profiles: profiles.map { |profile| profile.to_h.slice(:id, :label, :default_database, :default_schema, :search_path) } }
        else
          profile = authorized_profile!(service, context, profile_id)

          dialect = Dialect.for(profile)
          inspector = dialect.inspector.new(profile, context:, tool_name: "postgresql.read")
          actions = {
            "schemas" => -> { inspector.databases },
            "tables" => -> { inspector.tables(schema) if schema.present? },
            "describe" => -> { inspector.table(schema, table) if schema.present? && table.present? },
            "query" => -> { dialect.executor.new(profile, context:, tool_name: "postgresql.read").execute(sql, user: context.user, binds:, limit:) }
          }
          payload = actions[operation]&.call
          raise ArgumentError unless payload
        end
        MCP::Tool::Response.new([ { type: "text", text: JSON.pretty_generate(payload) } ])
      end
    rescue QueryExecutor::BlankStatement, QueryExecutor::WriteNotAllowed, QueryExecutor::Unavailable, SchemaInspector::Unavailable, SchemaInspector::NotFound => e
      MCP::Tool::Response.new([ { type: "text", text: e.message } ], error: true)
    rescue StandardError
      MCP::Tool::Response.new([ { type: "text", text: I18n.t("mysql_db_browser.pg_unavailable") } ], error: true)
    end
  end
end
