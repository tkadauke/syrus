require "mcp"

module MysqlDbBrowser
  # Gate discovery on configuration. Credential Store checks access for the
  # actual caller, engine and profile on each operation.
  class ChatToolSet
    include Syrus::Host::GatedToolSet

    gated_by plugin: MysqlDbBrowser, model: Syrus::Host::DatabaseProfiles, label: "MySQL DB Browser"

    TOOL_CLASSES = [
      ListConnectionsTool,
      ListDatabasesTool,
      ListTablesTool,
      DescribeTableTool,
      ExecuteQueryTool
    ].freeze

    coworker_grant(
      name: "mysql.read",
      label: "Read MySQL connections",
      description: "Browse and query selected agentic-access MySQL connections with enforced read-only access.",
      tools: TOOL_CLASSES,
      unconfigured_remediation: "Enable agentic access on a MySQL connection that has a usable stored credential " \
        "(DB Browser connection settings), then re-run discover_coworker_capabilities.",
      default_policy: "confirm",
      max_policy: "auto",
      scope: {
        options: lambda { |user:|
          context = Syrus::Host::ToolContext.new(surface: :chat, role: Syrus::Host::AgentRole::CHAT_PLANNER, user: user)
          AgenticAccess.safe_connection_metadata(context: context).pluck(:id)
        },
        label: ->(id) { Syrus::Host::MysqlConnection.find_by(id: id)&.label || "MySQL connection #{id}" },
        valid: lambda { |id, user:|
          context = Syrus::Host::ToolContext.new(surface: :chat, role: Syrus::Host::AgentRole::CHAT_PLANNER, user: user)
          AgenticAccess.safe_connection_metadata(context: context).any? { |connection| connection.fetch(:id).to_s == id.to_s }
        }
      }
    )

    def self.postgresql_ids(user)
      context = Syrus::Host::ToolContext.new(surface: :chat, role: Syrus::Host::AgentRole::CHAT_PLANNER, user:)
      Array(Syrus::Host::DatabaseProfiles.connections(context:, consumer: "postgresql.read")&.list).map(&:id)
    end

    def self.coworker_grants
      super + [ {
        name: "postgresql.read", label: "Read PostgreSQL profiles",
        description: PostgresqlReadTool.description_value, tools: [ PostgresqlReadTool.tool_name ],
        default_policy: "confirm", maximum_policy: "confirm",
        scope_options_callback: ->(user:) { postgresql_ids(user) },
        scope_label_callback: ->(id) { "PostgreSQL #{id}" },
        valid_scope_callback: ->(id, user:) { postgresql_ids(user).map(&:to_s).include?(id.to_s) }
      } ]
    end

    def self.available_for?(_chat_session, tier:)
      %i[essential deferred].include?(tier.to_sym) && gated?
    end

    def self.tool_classes
      return TOOL_CLASSES unless Syrus::Host::DatabaseProfiles.exists?(engine: "postgresql")

      TOOL_CLASSES + [ PostgresqlReadTool ]
    end

    DESCRIPTORS = {
      "db_browser_postgresql_read" => "postgresql.browser/read@v1",
      "mysql_db_browser_list_connections" => "mysql.connection/list@v1",
      "mysql_db_browser_list_databases" => "mysql.database/list@v1",
      "mysql_db_browser_list_tables" => "mysql.table/list@v1",
      "mysql_db_browser_describe_table" => "mysql.schema/read@v1",
      "mysql_db_browser_execute_query" => "mysql.query/execute@v1"
    }.freeze

    def self.tool_definitions(tier: nil, context: nil)
      super.map do |definition|
        if definition[:name] == PostgresqlReadTool.tool_name
          definition = definition.merge(coworker_safe: true, capability: "postgresql.read")
        end
        definition.merge(capability_descriptor: PermissionProvider.capability_descriptor(DESCRIPTORS.fetch(definition.fetch(:name))))
      end
    end
  end
end
