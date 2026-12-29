require "mcp"

module MysqlDbBrowser
  # Schema-browse and query-execution tools for workflow/chat agents,
  # gated per-connection rather than globally: availability only requires
  # the plugin to be enabled and at least one MysqlConnection to have opted
  # into agentic access, since the real authorization check (which specific
  # connection, per AgenticAccess) happens inside each tool's #call once the
  # agent names a mysql_connection_id.
  class ChatToolSet
    include Syrus::Host::GatedToolSet

    gated_by plugin: MysqlDbBrowser, model: Syrus::Host::MysqlConnection, label: "MySQL DB Browser"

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

    def self.postgresql? = Syrus::Host::DatabaseProfiles.configured?(engine: "postgresql")
    def self.coworker_discovery_state(chat_session)
      state = super
      state == :resource_unconfigured && postgresql? ? :available : state
    end

    def self.gated? = super || (MysqlDbBrowser.enabled? && postgresql?)
    def self.tool_classes
      return super unless MysqlDbBrowser.enabled? && postgresql?

      [ *super, PostgresqlReadTool ]
    end

    def self.postgresql_profiles(user)
      context = Syrus::Host::ToolContext.new(surface: :chat, role: Syrus::Host::AgentRole::CHAT_PLANNER, user:)
      Array(PostgresqlReadTool.service(context)&.list)
    end

    def self.coworker_grants
      super + [ {
        name: "postgresql.read", label: "Read PostgreSQL connections",
        description: "Inspect schemas and run read-only PostgreSQL queries.",
        default_policy: "confirm", maximum_policy: "auto", tools: [ PostgresqlReadTool.tool_name ],
        scope_options_callback: ->(user:) { postgresql_profiles(user).map(&:id) },
        scope_label_callback: ->(id) { "PostgreSQL #{id}" },
        valid_scope_callback: ->(id, user:) { postgresql_profiles(user).any? { |profile| profile.id.to_s == id.to_s } },
        unconfigured_remediation: "Enable agent access on a PostgreSQL profile with an authorized credential."
      } ]
    end

    def self.available_for?(_chat_session, tier:)
      %i[essential deferred].include?(tier.to_sym) && gated?
    end

    DESCRIPTORS = {
      "postgresql_read" => "postgresql.query/read@v1",
      "mysql_db_browser_list_connections" => "mysql.connection/list@v1",
      "mysql_db_browser_list_databases" => "mysql.database/list@v1",
      "mysql_db_browser_list_tables" => "mysql.table/list@v1",
      "mysql_db_browser_describe_table" => "mysql.schema/read@v1",
      "mysql_db_browser_execute_query" => "mysql.query/execute@v1"
    }.freeze

    def self.tool_definitions(tier: nil, context: nil)
      super.map do |definition|
        definition = definition.merge(coworker_safe: true, capability: "postgresql.read") if definition[:name] == PostgresqlReadTool.tool_name
        definition.merge(capability_descriptor: PermissionProvider.capability_descriptor(DESCRIPTORS.fetch(definition.fetch(:name))))
      end
    end
  end
end
