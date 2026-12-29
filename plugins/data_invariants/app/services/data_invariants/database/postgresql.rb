require "pg"

module DataInvariants
  class Database
    class Postgresql < Database
      # The database name lives inside the brokered payload. Recheck the
      # leased record's revision without reading that payload outside the broker.
      def source_current?(source)
        source.revision.present? && CredentialStore::Credential.where(id: credential_id).lock.pick(:updated_at) == source.revision
      end

      private

      def credential_tool(_actor) = "data_invariants"

      def driver_failure(error)
        return InvalidSql if PG::SyntaxError === error
        return InvalidSchema if PG::UndefinedTable === error || PG::UndefinedColumn === error
        # PostgreSQL reports a missing comparison operator after a type change as undefined_function.
        return InvalidSchema if PG::UndefinedFunction === error || PG::DatatypeMismatch === error
        return Interrupted if PG::QueryCanceled === error
        return Unsupported if PG::FeatureNotSupported === error

        Unavailable
      end

      def placeholder(index) = "$#{index}"
      def schema_expression = "CURRENT_SCHEMA()"
      def clock_sql = "SELECT EXTRACT(EPOCH FROM CURRENT_TIMESTAMP) AS epoch"

      def with_client(timeout_ms)
        host = CredentialStore::Credential.where(id: credential_id).pick(:safe_metadata).fetch("host")
        raise Unavailable unless /\A[a-zA-Z0-9.:-]+\z/.match?(host)

        revision = nil
        capture_revision = lambda do |credential|
          revision = credential.updated_at
          nil
        end
        CredentialStore::Broker.with_credential_payload(context: context, credential: credential_id,
          credential_validator: capture_revision,
          type: "data_invariants.postgresql", purpose: "Read Data Invariants target",
          tool_name: credential_tool(context), target: { host: host }) do |payload, metadata|
          settings = metadata.fetch(:safe_metadata)
          raise Unavailable unless settings.fetch("host") == host

          login = JSON.parse(payload)
          raise Unavailable unless %w[database username password].all? do |key|
            String === login[key] && login[key].present? && !login[key].include?("\0")
          end
          database = login.fetch("database")
          raise Unavailable unless /\A[a-zA-Z0-9_-]+\z/.match?(database)
          port = Integer(settings.fetch("port", 5432))
          raise Unavailable unless port.between?(1, 65_535)

          PG.connect(host: host, port: port, dbname: database, user: login.fetch("username"),
            password: login.fetch("password"), connect_timeout: [ 5, timeout_ms.fdiv(1000).ceil ].min, sslmode: "verify-full",
            options: "-c client_encoding=UTF8 -c search_path=public") do |client|
            client.set_notice_processor { |_| nil }
            yield client, Source.new(source_fingerprint(host, port, database, login.fetch("username")), revision)
          end
        end
      end

      # Preserve numeric and temporal cursor ordering without a catalog query.
      def result_types
        map = PG::TypeMapByOid.new
        [ 20, 21, 23 ].each { |oid| map.add_coder(PG::TextDecoder::Integer.new(oid: oid)) }
        [ 700, 701 ].each { |oid| map.add_coder(PG::TextDecoder::Float.new(oid: oid)) }
        map.add_coder(PG::TextDecoder::Numeric.new(oid: 1700))
        map.add_coder(PG::TextDecoder::Date.new(oid: 1082))
        map.add_coder(PG::TextDecoder::TimestampWithTimeZone.new(oid: 1184))
        map.add_coder(PG::TextDecoder::TimestampWithoutTimeZone.new(oid: 1114))
        map
      end

      # libpq's server timer cannot interrupt a stalled socket. Disable pg's
      # automatic blocking flush and wait in short, cancellable intervals.
      def flush(client, budget, deadline)
        until client.flush
          budget.wait_for_io(deadline) { |seconds| client.socket_io.wait_writable(seconds) }
        end
      end

      def ready(client, budget, deadline)
        loop do
          break if budget.wait_for_io(deadline) { |seconds| client.block(seconds) }
        end
      end

      # Consume the terminal nil even on a server error so the observation
      # fallback can reuse the connection. A timeout exits PG.connect instead.
      def command(client, budget, timeout_ms, sql)
        deadline = budget.io_deadline(timeout_ms)
        budget.guard!(poll: false)
        client.send_query(sql)
        flush(client, budget, deadline)
        ready(client, budget, deadline)
        result = client.sync_get_result || raise(Unavailable)
        ready(client, budget, deadline)
        raise Unavailable if client.sync_get_result

        result.check
        result.first
      ensure
        result&.clear
      end

      def observe(client, budget, timeout_ms)
        client.setnonblocking(true)
        budget.query(timeout_ms) do |ms|
          command(client, budget, timeout_ms, "SET statement_timeout = #{ms}")
          command(client, budget, timeout_ms, <<~SQL)
            SELECT EXTRACT(EPOCH FROM CURRENT_TIMESTAMP) AS epoch,
                   pg_is_in_recovery() AS replica,
                   EXTRACT(EPOCH FROM pg_last_xact_replay_timestamp()) AS replay_epoch,
                   pg_last_wal_replay_lsn() AS position
          SQL
        end
      rescue PG::InsufficientPrivilege, PG::UndefinedFunction
        budget.query(timeout_ms) do |ms|
          command(client, budget, timeout_ms, "SET statement_timeout = #{ms}")
          command(client, budget, timeout_ms, clock_sql)
        end
      end

      def stream(client, budget, sql, binds, timeout_ms, on_columns, before_dispatch, pages = nil)
        before_dispatch&.call
        client.setnonblocking(true)
        command(client, budget, timeout_ms, on_columns ? "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY" : "BEGIN READ ONLY")
        command(client, budget, timeout_ms, "SET LOCAL statement_timeout = #{timeout_ms}")
        command(client, budget, timeout_ms, "SET LOCAL TIME ZONE 'UTC'") if pages&.definition&.incremental
        client.type_map_for_results = result_types
        each_pass(binds, on_columns, pages, budget, timeout_ms) do |parameters, pass, targeted, duration|
          before_dispatch&.call
          command(client, budget, timeout_ms, "SET LOCAL statement_timeout = #{duration}") if duration < timeout_ms
          deadline = budget.io_deadline(duration)
          budget.guard!(poll: false)
          client.send_query_params(targeted || sql, parameters.map(&:pg_param))
          client.set_single_row_mode
          flush(client, budget, deadline)
          first = true
          loop do
            ready(client, budget, deadline)
            result = client.get_result
            break unless result

            begin
              result.check
              on_columns&.call(result.fields, pass) if first
              first = false
              result.each do |row|
                budget.row!(row)
                yield row, pass
              end
            ensure
              result.clear
            end
          end
        end
        # An interrupted stream leaves unread results. Closing the dedicated
        # connection aborts that transaction without draining the result set.
        command(client, budget, timeout_ms, "ROLLBACK")
      end
    end
  end
end
