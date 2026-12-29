require "mysql2"

module DataInvariants
  class Database
    class Mysql < Database
      def self.migration_profile(_context, _credential, profile)
        profile || raise(ProfileMigration::Unresolved, "missing")
      end

      def source_current?(source)
        connection = saved_profile(lock: true)
        compatible?(connection) && resolved_source(connection) == source
      rescue ActiveRecord::RecordNotFound, ActiveRecord::SoleRecordExceeded, Unavailable
        false
      end

      def authorize_execution!(actor)
        super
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

      def tls_options(connection) = CredentialStore::DatabaseConnections::Mysql.tls(connection.tls_mode)

      def compatible?(_connection) = true

      def resolved_source(connection)
        fingerprint = source_fingerprint(connection.host, connection.port, connection.default_database, connection.username)
        Source.new(fingerprint, connection.id)
      end

      def driver_failure(error)
        return Unavailable unless Mysql2::Error === error
        return InvalidSql if error.error_number == 1064
        return InvalidSchema if [ 1054, 1109, 1146 ].include?(error.error_number)
        return Interrupted if Mysql2::Error::TimeoutError === error || [ 1317, 3024 ].include?(error.error_number)
        return Unsupported if [ 1193, 1235, 1295 ].include?(error.error_number)

        Unavailable
      end

      def placeholder(_index) = "?"
      def schema_expression = "DATABASE()"
      def clock_sql = "SELECT UNIX_TIMESTAMP(CURRENT_TIMESTAMP(6)) AS epoch"

      def with_client(timeout_ms)
        raise Unavailable unless binding_current?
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
          client = CredentialStore::DatabaseConnections::Mysql.connect(**tls_options(connection),
            host: connection.host, port: connection.port, database: connection.default_database,
            username: connection.username, password: password, connect_timeout: [ 5, read_timeout ].min, read_timeout: read_timeout,
            reconnect: false, local_infile: false, encoding: "utf8mb4")
          yield client, resolved_source(connection)
        ensure
          client&.close
        end
      end

      def observe(client, budget, timeout_ms)
        clock = budget.query(timeout_ms) do |ms|
          client.query("SET SESSION max_execution_time = #{ms}")
          client.query(clock_sql).first
        end
        return clock unless @target.replica_credential_id || @target.limits["max_lag_seconds"]

        status = budget.query(timeout_ms) { client.query("SHOW REPLICA STATUS").first }
        return clock unless status

        clock.merge("replica" => "t", "lag" => status["Seconds_Behind_Source"],
          "position" => status["Exec_Source_Log_Pos"])
      rescue Mysql2::Error => error
        raise unless clock && [ 1064, 1142, 1227 ].include?(error.error_number)

        clock
      end

      def stream(client, budget, sql, binds, timeout_ms, on_columns, before_dispatch, pages = nil)
        before_dispatch&.call
        client.query("SET SESSION max_execution_time = #{timeout_ms}")
        client.query("SET SESSION time_zone = '+00:00'")
        client.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ") if on_columns
        client.query("START TRANSACTION READ ONLY")
        transaction_open = true
        before_dispatch&.call
        statement = client.prepare(sql)
        each_pass(binds, on_columns, pages, budget, timeout_ms) do |parameters, pass, targeted, duration|
          client.query("SET SESSION max_execution_time = #{duration}") if duration < timeout_ms
          probe = client.prepare(targeted) if targeted
          before_dispatch&.call
          result = (targeted ? probe : statement).execute(*parameters.map(&:value), stream: true, cache_rows: false, as: :hash,
            database_timezone: :utc, application_timezone: :utc)
          on_columns&.call(result.fields, pass)
          result.each do |row|
            budget.row!(row)
            yield row, pass
          end
        ensure
          probe&.close
        end
      ensure
        statement&.close
        client.query("ROLLBACK") if transaction_open
      end
    end
  end
end
