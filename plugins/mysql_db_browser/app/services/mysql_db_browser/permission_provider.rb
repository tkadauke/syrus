module MysqlDbBrowser
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = [ Syrus::Host::AgentRole::CHAT_PLANNER, Syrus::Host::AgentRole::WORKFLOW_IMPLEMENT ].freeze
    # Coworkers get the same capabilities as any chat, under their own rules.
    # Query execution included: QueryExecutor runs every coworker query in a
    # read-only transaction, so a coworker can be asked about -- and granted --
    # a SELECT like any chat, and a write is still refused at execution.
    READ_ROLES = (ROLES + [ Syrus::Host::AgentRole::COWORKER_CHAT, Syrus::Host::AgentRole::COWORKER ]).freeze
    READ_DEFAULTS = ROLES.index_with { :ask }.freeze
    COWORKER_READ_DEFAULTS = READ_ROLES.index_with { :ask }.freeze
    # Listing connections, databases and tables, and describing a table, read
    # and nothing else; the credential is how the read reaches the server, not
    # a second effect. The ceiling therefore admits a standing grant while the
    # default stays ask. Arbitrary query execution is a separate capability and
    # keeps its per-invocation ceiling.
    READ_DURATIONS = %i[invocation chat_session job permanent].freeze

    class << self
      def connection_scope(kind)
        {
          options: { hierarchy: %w[mysql_connection_id database table] },
          lookup: method(:lookup_connection),
          normalize: ->(scope, context:) { normalize_scope(scope, kind:) },
          validate: ->(scope, context:) { validate_scope(scope, kind:) },
          label: method(:scope_label),
          compare: method(:compare_scopes)
        }
      end

      def lookup_connection(identifier, context:)
        AgenticAccess.connection!(identifier, context: context[:mcp_context])
      rescue AgenticAccess::ConnectionNotFound, AgenticAccess::AccessDisabled
        nil
      end

      def normalize_scope(scope, kind:)
        value = scope.to_h.stringify_keys.slice("mysql_connection_id", "database", "table")
        if value.key?("mysql_connection_id")
          value["mysql_connection_id"] = Integer(value["mysql_connection_id"], exception: false)
        end
        value["database"] = value["database"].to_s if value.key?("database")
        value["table"] = value["table"].to_s if value.key?("table")
        value["kind"] = kind.to_s
        value
      end

      def validate_scope(scope, kind:)
        errors = []
        errors << "mysql_connection_id must be an integer" if scope.key?("mysql_connection_id") && !scope["mysql_connection_id"].is_a?(Integer)
        errors << "database requires mysql_connection_id" if scope["database"].present? && !scope["mysql_connection_id"].is_a?(Integer)
        errors << "table requires database" if scope["table"].present? && scope["database"].blank?
        errors
      end

      def scope_label(scope, context:)
        return "All MySQL #{scope.fetch('kind')} targets" unless scope["mysql_connection_id"]

        connection = Syrus::Host::MysqlConnection.find_by(id: scope.fetch("mysql_connection_id"))
        [ connection&.label || "MySQL connection #{scope.fetch('mysql_connection_id')}", scope["database"], scope["table"] ].compact.join(" / ")
      end

      def compare_scopes(left, right, context:)
        return :equal if left == right
        return :broader unless left["mysql_connection_id"]
        return :narrower unless right["mysql_connection_id"]
        return :disjoint unless left["mysql_connection_id"] == right["mysql_connection_id"]

        left_path = [ left["database"], left["table"] ].compact
        right_path = [ right["database"], right["table"] ].compact
        return :broader if right_path.first(left_path.length) == left_path
        return :narrower if left_path.first(right_path.length) == right_path

        :disjoint
      end

      def normalize_arguments(arguments)
        source = arguments.to_h.with_indifferent_access
        source.slice(:mysql_connection_id, :database, :table, :limit).stringify_keys.tap do |value|
          value["sql"] = source[:sql].to_s.strip.gsub(/\s+/, " ") if source.key?(:sql)
        end
      end

      def redact_arguments(arguments)
        normalize_arguments(arguments).tap { |value| value["sql"] = "[REDACTED SQL]" if value.key?("sql") }
      end
    end

    %i[connection database table query schema administrative].each do |kind|
      register_resource_scope(kind, **connection_scope(kind))
    end

    register_resource_scope(:postgresql_profile,
      options: { hierarchy: %w[profile_id], fields: [ { name: "profile_id", label: "PostgreSQL profile", type: "integer" } ] },
      lookup: ->(id, context:) { PostgresqlReadTool.service(context[:mcp_context])&.find(id) },
      normalize: ->(scope, context:) { scope.to_h.stringify_keys.transform_values { |id| Integer(id.to_s) } },
      validate: ->(scope, context:) { [ "Invalid profile" ] unless scope.empty? || (scope.keys == [ "profile_id" ] && scope["profile_id"].positive?) },
      compare: lambda { |left, right, context:|
        next :equal if left == right
        next :broader if left.empty?
        next :narrower if right.empty?

        :disjoint
      })

    register_capability(
      capability: "postgresql.read@v1", operation: "postgresql.query/read@v1",
      presentation: Syrus::Host::CapabilityPresentation.for(capability: "postgresql.read@v1", operation: "postgresql.query/read@v1"),
      effects: %i[network_read confidential_read credential_use], risk: :medium,
      requestable_roles: READ_ROLES, defaults: COWORKER_READ_DEFAULTS,
      maximum_autonomy: :permanent, authority_durations: READ_DURATIONS, resource_scope: :postgresql_profile,
      resource_scope_resolver: lambda { |args|
        input = args.to_h.stringify_keys
        input["action"] == "connections" ? {} : input.slice("profile_id")
      },
      classifier: lambda { |args|
        input = args.to_h.with_indifferent_access
        safe = %w[connections schemas tables describe].include?(input[:action]) ||
          (input[:action] == "query" && PostgresqlExecutor::Statement.allowed?(input[:sql].to_s.strip))
        { confidence: safe ? :certain : :ambiguous }
      },
      fingerprint_normalizer: ->(args) { args.to_h.stringify_keys },
      redactor: ->(args) { args.to_h.stringify_keys.except("sql", "binds") }
    )

    READ_OPERATIONS = {
      "mysql.connection/list@v1" => :connection,
      "mysql.database/list@v1" => :database,
      "mysql.table/list@v1" => :table,
      "mysql.schema/read@v1" => :schema
    }.freeze

    READ_OPERATIONS.each do |operation, scope|
      register_capability(
        capability: "mysql.read@v1", operation:, effects: %i[network_read confidential_read credential_use],
        presentation: Syrus::Host::CapabilityPresentation.for(capability: "mysql.read@v1", operation:),
        risk: :medium, requestable_roles: READ_ROLES, defaults: COWORKER_READ_DEFAULTS,
        maximum_autonomy: :permanent, authority_durations: READ_DURATIONS, resource_scope: scope,
        classifier: ->(_arguments) { { operation:, effects: %i[network_read confidential_read credential_use], risk: :medium, confidence: :certain } },
        fingerprint_normalizer: method(:normalize_arguments), redactor: method(:redact_arguments)
      )
    end

    # QueryClassification already separates a read from a write with certainty,
    # and it is the *classified* operation a permission rule matches on. Until
    # this was registered the read classification had no descriptor of its own,
    # so every query -- a plain SELECT included -- was judged against the
    # critical execute ceiling and could only ever be approved one invocation
    # at a time.
    #
    # Registering it gives an operator somewhere to grant: read-only SQL
    # against one connection can be allowed standing, scoped through the same
    # mysql_connection_id hierarchy as the metadata reads. The grant cannot be
    # widened by sending different SQL, because different SQL classifies as a
    # different operation -- a write, a schema change, an administrative
    # statement, or the ambiguous forms the classifier refuses to read
    # (multi-statement, executable comments, CTEs, EXPLAIN ANALYZE) all land on
    # execute@v1 below and still ask.
    register_capability(
      capability: "mysql.query@v1", operation: "mysql.query/read@v1",
      presentation: Syrus::Host::CapabilityPresentation.for(capability: "mysql.query@v1", operation: "mysql.query/read@v1"),
      effects: %i[network_read confidential_read credential_use],
      risk: :medium, requestable_roles: READ_ROLES, defaults: COWORKER_READ_DEFAULTS,
      maximum_autonomy: :permanent, authority_durations: READ_DURATIONS, resource_scope: :query,
      classifier: MysqlDbBrowser::QueryClassification,
      fingerprint_normalizer: method(:normalize_arguments), redactor: method(:redact_arguments)
    )

    register_capability(
      capability: "mysql.query@v1", operation: "mysql.query/execute@v1",
      presentation: Syrus::Host::CapabilityPresentation.for(capability: "mysql.query@v1", operation: "mysql.query/execute@v1"),
      effects: %i[network_read confidential_read credential_use external_write privilege_change operational destructive irreversible],
      risk: :critical, requestable_roles: READ_ROLES, defaults: COWORKER_READ_DEFAULTS,
      maximum_autonomy: :invocation, authority_durations: %i[invocation], resource_scope: :query,
      # Raw SQL: once for the family or the tool, but a named connection,
      # database or table (a staging database, say) may be allowed forever.
      breadth_ceilings: { family: :invocation, tool: :invocation, resource: :permanent },
      classifier: MysqlDbBrowser::QueryClassification,
      fingerprint_normalizer: method(:normalize_arguments), redactor: method(:redact_arguments)
    )

    register_permission_preset(
      name: "mysql_read_only", label: "MySQL read-only",
      description: "Ask before reading metadata or data from a selected MySQL target.",
      rules: READ_OPERATIONS.map do |operation, _scope|
        { capability: "mysql.read@v1", operation:, role: Syrus::Host::AgentRole::CHAT_PLANNER,
          policy: :ask, resource_scope: {}, constraints: {} }
      end
    )

    register_permission_preset(
      name: "mysql_query_operator", label: "MySQL query operator",
      description: "Ask for each query invocation against a selected MySQL target.",
      rules: [ {
        capability: "mysql.query@v1", operation: "mysql.query/execute@v1",
        role: Syrus::Host::AgentRole::CHAT_PLANNER, policy: :ask, resource_scope: {}, constraints: {}
      } ]
    )
  end
end
