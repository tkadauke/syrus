module MysqlDbBrowser
  class PostgresqlExecutor < QueryExecutor
    # Only the issuing administrator can signal a request. The shared cache
    # carries a short-lived flag, never a backend PID or a connection.
    def self.cancellation_key(user, connection, query_id)
      return unless query_id.is_a?(String) && query_id.match?(/\A[0-9a-f-]{36}\z/)

      "db-browser/cancel/#{user.id}/#{connection.id}/#{query_id}"
    end

    class Parameters < FilterTreeSqlCompiler::CompilationContext
      attr_reader :binds

      def initialize
        @binds = []
      end

      def quote(value)
        @binds << value
        "$#{binds.size}"
      end

      def quote_number(value)
        BigDecimal(value.to_s).finite? ? quote(value.to_s) : "NULL"
      rescue ArgumentError
        "NULL"
      end

      def quote_time(value)
        time = value.respond_to?(:iso8601) ? value : Time.zone.parse(value.to_s)
        raise FilterTreeSqlCompiler::UnsupportedOperator, I18n.t("mysql_db_browser.pg_invalid_date") unless time

        quote(time.iso8601(6))
      rescue ArgumentError
        raise FilterTreeSqlCompiler::UnsupportedOperator, I18n.t("mysql_db_browser.pg_invalid_date")
      end

      def boolean(value) = value ? "TRUE" : "FALSE"
    end

    def execute_select(user:, limit: DEFAULT_LIMIT)
      parameters = Parameters.new
      execute(yield(parameters), user:, limit:, binds: parameters.binds)
    end

    def execute(sql, user:, limit: DEFAULT_LIMIT, binds: [], query_id: nil)
      statement = sql.to_s.strip
      audit = QueryAudit.start!(connection:, user:, actor: context&.agent_actor, statement: "/* PostgreSQL request */")
      started = monotonic_now
      raise BlankStatement, I18n.t("mysql_db_browser.pg_blank") if statement.empty?
      unless CredentialStore::DatabaseConnections::Postgresql::BrowserSession.read?(sql) && valid_binds?(binds)
        raise WriteNotAllowed, I18n.t("mysql_db_browser.pg_read_only")
      end

      service = Syrus::Host::DatabaseProfiles.connections(context: credential_context, consumer: tool_name || Dialect::Postgresql.admin)
      raise Unavailable, I18n.t("mysql_db_browser.pg_unavailable") unless service

      result = service.with_postgresql_browser(connection.id) do |session|
        audit.update!(statement: session.redact(statement).safe_byteslice(0, QueryAudit::MAX_STATEMENT_BYTES))
        key = self.class.cancellation_key(user, connection, query_id)
        cancelled = -> { cancellation_requested?(key) } if key
        read_page(session, statement, binds, clamp_limit(limit), cancelled)
      end
      duration_ms = elapsed_ms(started)
      QueryAudit.succeed!(audit, row_count: result[:rows].size, duration_ms:)
      result.merge(available: true, statement: audit.statement, read_only: true, row_count: result[:rows].size,
        duration_ms:, generated_at: Time.current.iso8601)
    rescue StandardError => e
      QueryAudit.fail!(audit, error_message: e.message, duration_ms: elapsed_ms(started)) if audit
      raise Unavailable, e.message if e.is_a?(Syrus::Host::DatabaseProfiles::Unavailable)

      raise
    end

    private

    # Solid Cache remembers misses for the duration of the web request.
    # Give each poll its own local cache so a later cancel becomes visible.
    def cancellation_requested?(key)
      cache = Rails.cache
      return cache.read(key) unless cache.respond_to?(:with_local_cache)

      cache.with_local_cache { cache.read(key) }
    end

    def valid_binds?(values)
      values.is_a?(Array) && values.all? do |value|
        value.nil? || value == true || value == false || value.is_a?(Numeric) ||
          (value.is_a?(String) && !value.include?("\0"))
      end
    end

    def read_page(session, sql, binds, limit, cancelled)
      rows = []
      columns = nil
      bytes = 0
      truncated = false
      session.stream(sql, binds, cancelled:) do |names, row|
        columns ||= names
        next unless row

        # Even one very wide row must fit, including truncation markers.
        cell_limit = [ MAX_VALUE_BYTES, MAX_RESULT_BYTES / [ row.size, 1 ].max - "…".bytesize ].min
        values = row.map { |value| truncate_value(value, cell_limit) }
        bytes += retained_bytes(values)
        if rows.size >= limit || bytes > MAX_RESULT_BYTES
          truncated = true
          break
        end
        rows << values
      end
      { columns:, rows:, truncated: }
    end
  end
end
