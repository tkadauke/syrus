require "pg"

module DataInvariants
  class Database
    class Postgresql < Database
      def self.migration_profile(context, credential, profile)
        if credential.credential_type == ProfileBinding::SHARED_POSTGRESQL
          raise Unavailable unless profile && ProfileBinding.public_schema?(profile)

          return profile
        end
        raise Unavailable unless credential.credential_type == "data_invariants.postgresql"

        endpoint = ProfileBinding.legacy_endpoint(context, credential.id)
        if profile
          raise Unavailable unless ProfileBinding.public_schema?(profile) && endpoint.matches?(profile)
          return profile
        end

        Syrus::Host::DatabaseProfiles::Profile.new(id: nil, label: "Data Invariants PostgreSQL #{credential.id}",
          engine: "postgresql", **endpoint.to_h, default_schema: "public", search_path: [ "public" ],
          tls_mode: "verify_full", credential_store_credential_id: credential.id, agentic_access_enabled: false,
          allow_writes: false, created_at: nil, updated_at: nil)
      end

      private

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
      def clock_sql = CredentialStore::DatabaseConnections::InvariantSession::Postgresql::CLOCK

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
          budget.wait_for_io(deadline) { |seconds| client.wait_writable(seconds) }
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
          command(client, budget, timeout_ms, CredentialStore::DatabaseConnections::InvariantSession::Postgresql::OBSERVATION)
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
