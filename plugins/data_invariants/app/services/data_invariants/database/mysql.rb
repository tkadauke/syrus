require "mysql2"

module DataInvariants
  class Database
    class Mysql < Database
      def self.migration_profile(_context, _credential, profile)
        profile || raise(ProfileMigration::Unresolved, "missing")
      end

      private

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
