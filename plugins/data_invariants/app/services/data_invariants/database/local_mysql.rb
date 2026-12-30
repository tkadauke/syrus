module DataInvariants
  class Database
    # The Rails configuration identifies the destination only. The browser
    # leases a separate reader through the normal credential policy and audit.
    class LocalMysql < Mysql
      def self.primary = Target.connection_db_config.configuration_hash

      def self.dialect(_target)
        "mysql" if primary[:adapter] == "mysql2" && primary[:socket].blank?
      end

      def self.reader(target)
        return unless supported?(target)

        value = ENV["SYRUS_INVARIANTS_READER_CREDENTIAL_ID"]
        value.to_i if value&.match?(/\A[1-9][0-9]{0,18}\z/) && value.to_i < 2**63
      end

      def self.available?(context)
        target = Target.new(adapter: "syrus")
        target.credential_available? && new(target, context).available?
      end

      def available?
        return false unless "MysqlDbBrowser".safe_constantize&.enabled?

        authorize_execution!(context)
        compatible?(saved_profile)
      rescue ActiveRecord::RecordNotFound, ActiveRecord::SoleRecordExceeded, Rejected
        false
      end

      def source_current?(source)
        connection = saved_profile(lock: true)
        compatible?(connection) && resolved_source(connection) == source
      rescue ActiveRecord::RecordNotFound, ActiveRecord::SoleRecordExceeded, Unavailable
        false
      end

      def authorize_execution!(actor)
        credential = ActionPolicy.new(actor).authorize_credential!(@target)
        raise Rejected unless credential&.active?

        allowed = Array(credential.allowed_tools)
        raise Rejected unless allowed.empty? || allowed.include?(credential_tool(actor))
        return if actor.surface == context.surface

        connection = saved_profile
        raise Rejected if actor.chat? && !connection.agentic_access_enabled
      rescue ActiveRecord::SoleRecordExceeded, Unavailable
        raise Rejected
      end

      private

      def credential_tool(actor)
        return "mysql_db_browser_execute_query" if actor.chat? || actor.surface == :api

        material = "MysqlDbBrowser::CredentialMaterial".safe_constantize || raise(Rejected)
        material::ADMIN_TOOL_NAME
      end

      def resolved_source(connection)
        fingerprint = source_fingerprint(connection.host, connection.port, connection.default_database, connection.username)
        Source.new(fingerprint, connection.id)
      end

      def with_client(timeout_ms, operation:)
        raise Unavailable unless "MysqlDbBrowser".safe_constantize&.enabled?

        connection = saved_profile
        raise Unavailable unless compatible?(connection) && connection.default_database.present?
        raise Unavailable if context.chat? && !connection.agentic_access_enabled

        material = "MysqlDbBrowser::CredentialMaterial".safe_constantize || raise(Unavailable)
        CredentialStore::Broker.with_credential_payload(context: context, credential: credential_id,
          type: material::CREDENTIAL_TYPE, purpose: "Read Data Invariants target",
          tool_name: credential_tool(context), target: { host: connection.host }) do |password, _|
          # EXPLAIN may fall outside the server SELECT timer. Bound socket waits too.
          read_timeout = timeout_ms.fdiv(1000).ceil
          client = CredentialStore::DatabaseConnections::Mysql.connect(
            host: connection.host, port: connection.port, database: connection.default_database,
            username: connection.username, password: password, connect_timeout: [ 5, read_timeout ].min, read_timeout: read_timeout,
            reconnect: false, local_infile: false, encoding: "utf8mb4")
          yield client, resolved_source(connection)
        ensure
          client&.close
        end
      end

      def saved_profile(lock: false)
        Syrus::Host::MysqlConnection.where(credential_store_credential_id: credential_id).lock(lock).sole
      end

      def compatible?(connection)
        config = self.class.primary
        credential_id == self.class.reader(@target) && credential_id.present? &&
          !connection.allow_writes? && connection.username.present? &&
          config[:username].present? && connection.username != config[:username] &&
          config[:host].present? && connection.host == config[:host] &&
          connection.port.to_s == (config[:port] || 3306).to_s &&
          connection.default_database == config[:database]
      end
    end
  end
end
