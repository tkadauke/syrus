module MysqlDbBrowser
  class ConnectionTester
    extend ClientFactory

    def self.test(connection, context: nil, override_password: nil)
      raise ArgumentError, "Expected a MySQL connection" unless connection.engine == "mysql"

      context ||= Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: Syrus::Host::Current.user)
      service = Syrus::Host::DatabaseProfiles.connections(context:, consumer: CredentialMaterial::ADMIN_TOOL_NAME)
      service&.test(connection.id, override_password:) || { success: false, error: "Database connection unavailable" }
    end

    def self.test_params(host:, port:, username:, password:, database: nil, tls_mode: nil)
      draft = Syrus::Host::MysqlConnection.new(host:, port:, username:, default_database: database, tls_mode:)
      ClientOptions.with_client(draft, password) { |client, engine| engine.probe(client) }
      { success: true }
    rescue CredentialStore::DatabaseConnections::Unavailable => e
      { success: false, error: e.message }
    end
  end
end
