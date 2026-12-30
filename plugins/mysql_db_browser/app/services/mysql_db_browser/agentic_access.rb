module MysqlDbBrowser
  # Translate the shared connection policy into the browser's MCP metadata,
  # setup hints and coworker audit events.
  class AgenticAccess
    extend Syrus::Host::AgenticConnection

    class ConnectionNotFound < StandardError; end
    class AccessDisabled < StandardError; end
    class WriteAccessDisabled < StandardError; end

    RESOURCE_NAME = "MySQL connection"
    SETTINGS_LOCATION = "DB Browser connection settings"

    SAFE_METADATA_FIELDS = %i[
      id
      label
      engine
      default_database
      agentic_access_enabled
      allow_writes
      created_at
      updated_at
    ].freeze

    def self.safe_connection_metadata(context:)
      service = Syrus::Host::DatabaseProfiles.connections(context:, consumer: "mysql_db_browser_list_databases")
      Array(service&.list).map do |profile|
        profile.to_h.slice(*SAFE_METADATA_FIELDS).merge(
          created_at: profile.created_at.iso8601, updated_at: profile.updated_at.iso8601
        )
      end
    end

    def self.connection!(id, context:, tool_name: nil)
      service = Syrus::Host::DatabaseProfiles.connections(context:, consumer: tool_name || "mysql_db_browser_list_databases")
      summary = service&.find_for_agent!(id)
      connection = Syrus::Host::MysqlConnection.find_by(id: summary.id) if summary
      return connection if connection

      audit_coworker_refusal!(context:, tool_name:)
      raise ConnectionNotFound, "#{RESOURCE_NAME} #{id.inspect} was not found."
    rescue CredentialStore::DatabaseConnections::Disabled
      raise AccessDisabled, "Agentic access is disabled for this connection. An admin must enable it from #{SETTINGS_LOCATION}."
    end

    # Write gate for a connection QueryExecutor already resolved via
    # connection! - see Syrus::Host::AgenticConnection#require_write_access!
    # for why this takes the record itself rather than an id.
    def self.connection_with_write_access!(connection)
      require_write_access!(
        connection,
        resource_name: RESOURCE_NAME, settings_location: SETTINGS_LOCATION,
        write_access_disabled_error: WriteAccessDisabled
      )
    end

    def self.audit_coworker_tool_call!(context:, tool_name:, success:, error_message: nil)
      return unless context&.role.in?([ Syrus::Host::AgentRole::COWORKER_CHAT, Syrus::Host::AgentRole::COWORKER ])

      connection = Syrus::Host::MysqlConnection.find_by(id: context.capability_scopes["mysql.read"])
      return unless connection

      QueryAudit.record_tool_call!(connection: connection, user: context.user, actor: context.agent_actor,
        tool_name: tool_name, success: success, error_message: error_message)
    end

    def self.audit_coworker_refusal!(context:, tool_name:)
      return if tool_name.blank?

      audit_coworker_tool_call!(context: context, tool_name: tool_name, success: false,
        error_message: "Rejected: MySQL connection was not found or is outside the coworker grant scope.")
    end
    private_class_method :audit_coworker_refusal!
  end
end
