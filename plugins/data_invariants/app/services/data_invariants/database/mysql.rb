require "mysql2"

module DataInvariants
  class Database
    class Mysql < Database
      private

      def placeholder(_index) = "?"
      def schema_expression = "DATABASE()"
      def clock_sql = "SELECT UNIX_TIMESTAMP() AS epoch"

      def with_client
        raise Unavailable unless "MysqlDbBrowser".safe_constantize&.enabled?

        connection = Syrus::Host::MysqlConnection.where(credential_store_credential_id: credential_id).sole
        raise Unavailable if connection.default_database.blank?

        material = "MysqlDbBrowser::CredentialMaterial".safe_constantize || raise(Unavailable)
        material.with_password(connection, context: context,
          purpose: "Read Data Invariants target", tool_name: material::ADMIN_TOOL_NAME) do |password, _|
          client = Mysql2::Client.new(host: connection.host, port: connection.port, database: connection.default_database,
            username: connection.username, password: password, connect_timeout: 5, read_timeout: 65,
            reconnect: false, local_infile: false, encoding: "utf8mb4")
          yield client
        ensure
          client&.close
        end
      end

      def stream(client, sql, binds, timeout_ms, on_columns)
        client.query("SET SESSION max_execution_time = #{timeout_ms}")
        client.query("SET SESSION time_zone = '+00:00'")
        client.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ") if on_columns
        client.query("START TRANSACTION READ ONLY")
        transaction_open = true
        statement = client.prepare(sql)
        (on_columns ? 2 : 1).times do |pass|
          result = statement.execute(*binds.map(&:value), stream: true, cache_rows: false, as: :hash,
            database_timezone: :utc, application_timezone: :utc)
          on_columns&.call(result.fields, pass)
          result.each { |row| yield row, pass }
        end
      ensure
        statement&.close
        client.query("ROLLBACK") if transaction_open
      end
    end
  end
end
