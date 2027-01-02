module MysqlDbBrowser
  class PostgresqlExecutor < QueryExecutor
    Statement = CredentialStore::DatabaseConnections::Postgresql::ReadStatement

    def execute(sql, user:, limit: DEFAULT_LIMIT, binds: [])
      statement = sql.to_s.strip
      unless Statement.allowed?(statement) && valid_binds?(binds)
        message = I18n.t("mysql_db_browser.postgresql_read_only")
        audit!(statement:, read_only: false, user:, success: false, error_message: message)
        raise (statement.blank? ? BlankStatement : WriteNotAllowed), message
      end

      run(user, limit) do |session|
        binds.each { |value| session.bind(value) }
        statement
      end
    end

    def execute_select(user:, limit: DEFAULT_LIMIT, &block)
      run(user, limit, &block)
    end

    private

    def valid_binds?(values)
      values.is_a?(Array) && values.size <= 1_000 && values.all? do |value|
        value.nil? || value == true || value == false || value.is_a?(Numeric) ||
          (value.is_a?(String) && !value.include?("\0"))
      end
    end

    def run(user, limit)
      started = monotonic_now
      audit = QueryAudit.start!(connection:, user:, actor: context&.agent_actor, statement: "/* PostgreSQL read */")
      service = Syrus::Host::DatabaseProfiles.connections(context: credential_context, consumer: tool_name || Dialect::Postgresql.admin)
      raise Unavailable unless service

      service.with_postgresql_browser(connection.id, expected_updated_at: connection.updated_at) do |session|
        sql = yield session
        statement = session.redact(sql)
        audit.update!(statement: statement.safe_byteslice(0, QueryAudit::MAX_STATEMENT_BYTES))
        payload = read_rows(session, sql, clamp_limit(Integer(limit.to_s, exception: false) || DEFAULT_LIMIT))
        duration_ms = elapsed_ms(started)
        QueryAudit.succeed!(audit, row_count: payload[:row_count], duration_ms:)
        payload.merge(statement:, read_only: true, duration_ms:, generated_at: Time.current.iso8601)
      end
    rescue StandardError => e
      message = e.is_a?(Syrus::Host::DatabaseProfiles::Unavailable) ? e.message : "PostgreSQL read failed"
      QueryAudit.fail!(audit, error_message: message, duration_ms: elapsed_ms(started)) if audit
      raise unless e.is_a?(Syrus::Host::DatabaseProfiles::Unavailable)

      raise Unavailable, e.message
    end

    def read_rows(session, sql, limit)
      columns = nil
      rows = []
      bytes = 0
      truncated = false
      reader_truncated = session.stream(sql, limit:) do |fields, row|
        bytes = fields.sum(&:bytesize) unless columns
        columns ||= fields
        next unless row

        values = truncate_row(row)
        bytes += retained_bytes(values)
        if rows.length >= limit || bytes > MAX_RESULT_BYTES
          truncated = true
          break
        end
        rows << values
      end
      { available: true, columns:, rows:, row_count: rows.length, truncated: truncated || reader_truncated }
    end
  end
end
