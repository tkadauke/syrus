module CredentialStore
  class DatabaseConnections
    # Only the fixed session controls and bound statements needed by the
    # invariant SQL compiler are available. Never expose the connection.
    class InvariantSession < Session
      def authorize_read!(sql)
        authorize!
        raise Unavailable unless @transaction && sql.match?(/\A\s*(?:EXPLAIN\s+)?(?:SELECT|WITH)\b/i)
        # The compiler allows quoted strings with doubled single quotes.
        raise Unavailable if sql.gsub(/'(?:[^'\\]|'')*'/, "''").match?(%r{;|\x00|/\*|\bINTO\b}i)
      end

      class Mysql < InvariantSession
        COMMANDS = [
          "SET SESSION time_zone = '+00:00'", "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ",
          "START TRANSACTION READ ONLY", "ROLLBACK", "SHOW REPLICA STATUS",
          "SELECT UNIX_TIMESTAMP(CURRENT_TIMESTAMP(6)) AS epoch"
        ].freeze

        class Statement
          def initialize(session, statement, sql)
            @session, @statement, @sql = session, statement, sql
          end

          def inspect = "#<#{self.class.name}>"
          def as_json(*) = {}

          def execute(*binds, **options)
            @session.authorize_read!(@sql)
            # mysql2 cursors can expose the SELECT metadata for EXPLAIN.
            # Buffer only the optimizer plan. Rule rows still stream.
            options.merge!(stream: false, cache_rows: true) if @sql.start_with?("EXPLAIN ")
            @statement.execute(*binds, **options)
          end

          def close = @statement.close
        end

        def prepare(sql)
          authorize_read!(sql)
          Statement.new(self, @client.prepare(sql), sql)
        end

        def query(sql)
          raise Unavailable unless COMMANDS.include?(sql) || sql.match?(/\ASET SESSION max_execution_time = [1-9]\d*\z/)
          authorize! unless sql == "ROLLBACK"
          @transaction = false if sql == "ROLLBACK"
          result = @client.query(sql)
          @transaction = true if sql == "START TRANSACTION READ ONLY"
          result
        end
      end

      class Postgresql < InvariantSession
        CLOCK = "SELECT EXTRACT(EPOCH FROM CURRENT_TIMESTAMP) AS epoch".freeze
        OBSERVATION = <<~SQL.freeze
          SELECT EXTRACT(EPOCH FROM CURRENT_TIMESTAMP) AS epoch,
                 pg_is_in_recovery() AS replica,
                 EXTRACT(EPOCH FROM pg_last_xact_replay_timestamp()) AS replay_epoch,
                 pg_last_wal_replay_lsn() AS position
        SQL
        COMMANDS = [
          "BEGIN READ ONLY", "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY",
          "SET LOCAL TIME ZONE 'UTC'", "ROLLBACK", CLOCK, OBSERVATION
        ].freeze

        delegate :setnonblocking, :flush, :block, :sync_get_result, :get_result, :type_map_for_results=,
          :set_single_row_mode, to: :@client

        def wait_writable(seconds) = @client.socket_io.wait_writable(seconds)

        def send_query(sql)
          raise Unavailable unless COMMANDS.include?(sql) || sql.match?(/\ASET (?:LOCAL )?statement_timeout = [1-9]\d*\z/)
          authorize! unless sql == "ROLLBACK"
          @transaction = true if sql.start_with?("BEGIN")
          @transaction = false if sql == "ROLLBACK"
          @client.send_query(sql)
        end

        def send_query_params(sql, params)
          authorize_read!(sql)
          @client.send_query_params(sql, params)
        end
      end
    end
  end
end
