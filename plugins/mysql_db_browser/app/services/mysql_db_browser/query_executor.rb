require "mysql2"

module MysqlDbBrowser
  # Executes ad hoc SQL (raw Query-tab statements, or a content-grid SELECT
  # built server-side) against an external MysqlConnection with the same
  # guardrail posture as AdminMysql::Inspector: a statement-timeout hint,
  # row-limit clamping (via streaming - never buffers more than limit+1
  # rows), long-value truncation via safe_byteslice, and structured
  # GRANT-error hints. Every attempt, successful or not, is recorded to
  # MysqlQueryAudit.
  #
  # Read-only is the default posture: anything that isn't a SELECT, SHOW,
  # DESCRIBE, or EXPLAIN-style diagnostic statement is rejected unless the
  # connection has explicitly opted into writes (MysqlConnection#allow_writes).
  # A WITH-prefixed statement is only read-only when its terminal statement
  # (after every CTE definition) is a SELECT/TABLE - `WITH x AS (...) UPDATE`/
  # `DELETE`/`INSERT` still require write access despite the leading WITH.
  # SELECT ... INTO OUTFILE/DUMPFILE is always rejected, even with writes
  # enabled - it can write an arbitrary file to the MySQL server's
  # filesystem instead of modifying table data, which is outside this
  # console's intended safe envelope.
  class QueryExecutor
    CONNECT_TIMEOUT_SECONDS = 5
    QUERY_TIMEOUT_MS = 5_000
    DEFAULT_LIMIT = 100
    MAX_LIMIT = 500
    MAX_VALUE_BYTES = 2_000
    MAX_RESULT_BYTES = 1_000_000

    class Unavailable < StandardError; end
    class WriteNotAllowed < StandardError; end
    class FilesystemWriteNotAllowed < WriteNotAllowed; end
    class LockingStatementNotAllowed < WriteNotAllowed; end
    class BlankStatement < StandardError; end

    class_attribute :client_factory, default: ->(options) { Mysql2::Client.new(**options) }

    def initialize(connection, context: nil, tool_name: nil)
      @connection = connection
      @context = context
      @tool_name = tool_name
    end

    # Raw-statement path: the Query tab and the Live-diagnostics tab's
    # canned system-table SELECTs. Rejects non-SELECT statements up front,
    # before ever opening a connection, unless the connection allows writes.
    def execute(sql, user:, limit: DEFAULT_LIMIT)
      statement = sql.to_s.strip
      if statement.blank?
        audit!(statement: "/* #{QueryAudit::TOOL_CALL_PREFIX}: #{tool_name} (blank statement) */", read_only: true,
          user: user, success: false, error_message: "Rejected: SQL statement is blank")
        raise BlankStatement, "SQL statement is blank"
      end

      if filesystem_write_statement?(statement)
        message = "SELECT ... INTO OUTFILE/DUMPFILE writes a file to the MySQL server's filesystem rather than " \
                  "modifying table data, so it is never permitted through this read-only-by-default console - " \
                  "even on a connection with write access enabled. The mitigating control is that the " \
                  "connection's configured MySQL user should also lack the FILE privilege."
        audit!(statement: statement, read_only: false, user: user, success: false, error_message: "Rejected: #{message}")
        raise FilesystemWriteNotAllowed, message
      end

      read_only = read_only_statement?(statement)
      if read_only && locking_statement?(statement)
        message = "Locking reads (FOR UPDATE, FOR SHARE, LOCK IN SHARE MODE) and lock/sleep functions " \
                  "(GET_LOCK, SLEEP, BENCHMARK, ...) can hold locks or connections, so they are not " \
                  "permitted through this read-only console."
        audit!(statement: statement, read_only: false, user: user, success: false, error_message: "Rejected: #{message}")
        raise LockingStatementNotAllowed, message
      end
      unless read_only
        if context&.role.in?([ Syrus::Host::AgentRole::COWORKER_CHAT, Syrus::Host::AgentRole::COWORKER ])
          audit!(statement: statement, read_only: false, user: user, success: false, error_message: "Rejected: coworker MySQL access is read-only.")
          raise WriteNotAllowed, "Coworker MySQL access is read-only. Only SELECT, SHOW, DESCRIBE, EXPLAIN, and read-only CTE statements are permitted."
        end
        begin
          AgenticAccess.connection_with_write_access!(connection)
        rescue AgenticAccess::WriteAccessDisabled
          audit!(statement: statement, read_only: read_only, user: user, success: false, error_message: "Rejected: this connection is read-only.")
          raise WriteNotAllowed, "This connection is read-only. Enable write access on the connection to run non-SELECT statements."
        end
      end

      with_client { |client| run_and_audit(client, statement, read_only: read_only, user: user, limit: limit) }
    end

    # Content-grid path: the caller builds the final SELECT from the
    # yielded, already-connected client (so a FilterTreeSqlCompiler can
    # escape WHERE-clause values through the same client that will run the
    # query). Always read-only by construction - there is no code path for
    # the block to hand back anything but a SELECT.
    def execute_select(user:, limit: DEFAULT_LIMIT)
      with_client do |client|
        statement = yield(client).to_s.strip
        raise BlankStatement, "SQL statement is blank" if statement.blank?

        run_and_audit(client, statement, read_only: true, user: user, limit: limit)
      end
    end

    private

    attr_reader :connection, :context, :tool_name

    def with_client
      CredentialMaterial.with_password(connection, context: credential_context, purpose: "execute MySQL query", tool_name: tool_name) do |password, _metadata|
        client = build_client(password)
        yield client
      ensure
        client&.close
      end
    rescue Mysql2::Error => e
      raise Unavailable, e.message
    rescue CredentialMaterial::CredentialStoreUnavailable, CredentialStore::Broker::Error => e
      raise Unavailable, e.message
    end

    def run_and_audit(client, statement, read_only:, user:, limit:)
      audit = QueryAudit.start!(connection: connection, user: user, actor: context&.agent_actor, statement: statement, read_only: read_only)
      started_at = monotonic_now
      begin
        payload = read_only ? run_read_only(client, statement, clamp_limit(limit)) : run_write(client, statement)
        duration_ms = elapsed_ms(started_at)
        QueryAudit.succeed!(audit, row_count: payload[:row_count], duration_ms: duration_ms)
        payload.merge(statement: statement, read_only: read_only, duration_ms: duration_ms, generated_at: Time.current.iso8601)
      rescue StandardError => e
        duration_ms = elapsed_ms(started_at)
        QueryAudit.fail!(audit, error_message: e.message, duration_ms: duration_ms)
        raise unless e.is_a?(Mysql2::Error)

        { available: false, statement: statement, read_only: read_only, error: error_payload(e), duration_ms: duration_ms, generated_at: Time.current.iso8601 }
      end
    end

    def read_only_statement?(statement)
      return false if executable_comment?(statement)
      return true if statement.match?(/\A(SELECT|SHOW|DESCRIBE|DESC)\b/i)
      return explain_statement?(statement) if statement.match?(/\AEXPLAIN\b/i)
      return read_only_with_statement?(statement) if statement.match?(/\AWITH\b/i)

      false
    end

    # MySQL executes the contents of version-gated `/*! ... */` comments.
    # Treat their presence outside strings and inert comments as potentially
    # mutating instead of letting the CTE parser skip executable SQL.
    def executable_comment?(statement)
      i = 0

      while i < statement.length
        char = statement[i]
        if [ "'", "\"", "`" ].include?(char)
          i = skip_quoted(statement, i, char) + 1
        else
          return true if statement[i, 3] == "/*!"

          comment_end = skip_comment(statement, i)
          i = comment_end.is_a?(Integer) ? comment_end : i + 1
        end
      end

      false
    end

    # SELECT ... INTO OUTFILE/DUMPFILE doesn't touch table data - it's
    # classified read-only by the grammar above - but it writes an
    # arbitrary file to the MySQL server's filesystem when the connected
    # user has the FILE privilege, which is outside this console's safe
    # read-only envelope regardless of the connection's allow_writes flag.
    def filesystem_write_statement?(statement)
      sql_without_comments(statement).match?(/\bINTO\s+(OUTFILE|DUMPFILE)\b/i)
    end

    LOCKING_CLAUSE = /\bFOR\s+(?:UPDATE|SHARE)\b|\bLOCK\s+IN\s+SHARE\s+MODE\b/i
    LOCK_OR_SLEEP_FUNCTION = /\b(?:GET_LOCK|RELEASE_LOCK|RELEASE_ALL_LOCKS|IS_FREE_LOCK|IS_USED_LOCK|SLEEP|BENCHMARK|WAIT_FOR_EXECUTED_GTID_SET|SOURCE_POS_WAIT|MASTER_POS_WAIT)\s*\(/i

    # Reads run in a read-only transaction, which stops data writes but not
    # row locks, named locks, or long sleeps. Decided from the statement with
    # comments removed and quoted text masked, so literal content cannot
    # trigger or hide a match.
    def locking_statement?(statement)
      normalized = sql_without_comments(statement)
      normalized.match?(LOCKING_CLAUSE) || normalized.match?(LOCK_OR_SLEEP_FUNCTION)
    end

    # MySQL treats ordinary comments as token whitespace, but executes the
    # body of version comments (`/*! ... */`). Normalize both forms before
    # applying security classifications, while masking quoted values and
    # identifiers so keyword-shaped literal content cannot affect the result.
    def sql_without_comments(statement)
      normalized = +""
      i = 0

      while i < statement.length
        char = statement[i]

        if [ "'", "\"", "`" ].include?(char)
          closing_index = skip_quoted(statement, i, char)
          normalized << " "
          i = closing_index + 1
        elsif statement[i, 3] == "/*!"
          closing_index = statement.index("*/", i + 3)
          body_end = closing_index || statement.length
          body = statement[(i + 3)...body_end].to_s.sub(/\A\d{5,6}\s*/, "")
          normalized << " " << sql_without_comments(body) << " "
          i = closing_index ? closing_index + 2 : statement.length
        elsif statement[i, 2] == "/*"
          closing_index = statement.index("*/", i + 2)
          normalized << " "
          i = closing_index ? closing_index + 2 : statement.length
        elsif char == "#"
          newline_index = statement.index("\n", i + 1)
          normalized << " "
          i = newline_index || statement.length
        elsif statement[i, 2] == "--" && statement[i + 2]&.match?(/\s/)
          newline_index = statement.index("\n", i + 3)
          normalized << " "
          i = newline_index || statement.length
        else
          normalized << char
          i += 1
        end
      end

      normalized
    end

    def explain_statement?(statement)
      rest = statement.sub(/\AEXPLAIN\b/i, "").strip
      return false if rest.blank?

      analyze = rest.match?(/\AANALYZE\b/i)
      rest = rest.sub(/\AANALYZE\b/i, "").strip
      rest = rest.sub(/\AFORMAT\s*=\s*(?:TRADITIONAL|JSON|TREE)\b/i, "").strip
      return read_only_with_statement?(rest) if analyze && rest.match?(/\AWITH\b/i)

      pattern = analyze ? /\A(SELECT|TABLE)\b/i : /\A(SELECT|WITH|TABLE|UPDATE|DELETE|INSERT|REPLACE)\b/i
      rest.match?(pattern)
    end

    # A `WITH ...` statement is only read-only when its terminal statement
    # (after every CTE definition) is a SELECT/TABLE - `WITH x AS (...)
    # UPDATE/DELETE/INSERT` mutates despite starting with the WITH keyword.
    # Parses past the CTE definitions (comment/quote-aware, balanced-paren
    # matching)
    # to find that terminal keyword rather than keying off the leading WITH
    # alone. A CTE list Syrus can't parse is treated as NOT read-only,
    # erring toward requiring write access rather than assuming safety.
    def read_only_with_statement?(statement)
      terminal = terminal_statement_after_ctes(statement)
      return false if terminal.nil?

      terminal.match?(/\A(SELECT|TABLE)\b/i)
    end

    def terminal_statement_after_ctes(statement)
      rest = statement.sub(/\AWITH\b/i, "").strip
      rest = rest.sub(/\ARECURSIVE\b/i, "").strip

      loop do
        name_match = rest.match(/\A(`[^`]+`|"(?:[^"]|"")*"|[A-Za-z_][A-Za-z0-9_$]*)/)
        return nil unless name_match

        rest = rest[name_match[0].length..].to_s.lstrip

        if rest.start_with?("(")
          close_index = matching_paren_index(rest, 0)
          return nil unless close_index

          rest = rest[(close_index + 1)..].to_s.lstrip
        end

        as_match = rest.match(/\AAS\b/i)
        return nil unless as_match

        rest = rest[as_match[0].length..].to_s.lstrip
        return nil unless rest.start_with?("(")

        close_index = matching_paren_index(rest, 0)
        return nil unless close_index

        rest = rest[(close_index + 1)..].to_s.lstrip

        if rest.start_with?(",")
          rest = rest[1..].to_s.lstrip
        else
          break
        end
      end

      rest
    end

    # Finds the index (within str) of the ")" matching the "(" at
    # open_index, skipping over comments and quoted string/identifier literals
    # so their quotes/parens don't affect the count. Unterminated block comments
    # make the CTE unparseable and therefore non-read-only.
    def matching_paren_index(str, open_index)
      depth = 0
      i = open_index
      len = str.length

      while i < len
        char = str[i]
        case char
        when "("
          depth += 1
          i += 1
        when ")"
          depth -= 1
          return i if depth.zero?

          i += 1
        when "'", "\"", "`"
          i = skip_quoted(str, i, char) + 1
        else
          comment_end = skip_comment(str, i)
          return nil if comment_end == :unterminated

          i = comment_end || i + 1
        end
      end

      nil
    end

    # Returns the index of the closing quote matching quote_char at
    # start_index, honoring backslash escapes (not applicable to backtick
    # identifiers) and doubled-quote escaping (`''`, `""`, `` `` ``).
    def skip_quoted(str, start_index, quote_char)
      i = start_index + 1
      len = str.length

      while i < len
        char = str[i]

        if char == "\\" && quote_char != "`"
          i += 2
        elsif char == quote_char
          if str[i + 1] == quote_char
            i += 2
          else
            return i
          end
        else
          i += 1
        end
      end

      len - 1
    end

    def skip_comment(str, start_index)
      if str[start_index, 2] == "/*"
        close_index = str.index("*/", start_index + 2)
        return :unterminated unless close_index

        close_index + 2
      elsif str[start_index] == "#" || mysql_dash_comment?(str, start_index)
        newline_index = str.index("\n", start_index + 1)
        newline_index || str.length
      end
    end

    def mysql_dash_comment?(str, start_index)
      str[start_index, 2] == "--" && str[start_index + 2]&.match?(/[[:space:]]/)
    end

    def build_client(password)
      self.class.client_factory.call(
        **ClientOptions.tls(connection.tls_mode),
        host: connection.host,
        port: connection.port,
        username: connection.username,
        password: password,
        database: connection.default_database.presence,
        connect_timeout: CONNECT_TIMEOUT_SECONDS,
        read_timeout: CONNECT_TIMEOUT_SECONDS
      )
    end

    def credential_context
      context || Syrus::Host::ToolContext.new(surface: Syrus::Host::MysqlConnection::ADMIN_SURFACE, role: nil, user: Syrus::Host::Current.user)
    end

    def run_select(client, statement, limit)
      result = client.query(mysql_timeout_hint(statement), stream: true, cache_rows: false, as: :array)
      columns = result.fields
      rows = []
      result_bytes = 0
      truncated = false

      result.each do |row|
        truncated_row = truncate_row(row)
        row_bytes = retained_bytes(truncated_row)
        if rows.length >= limit || result_bytes + row_bytes > MAX_RESULT_BYTES
          # Stop reading. The rest of this streamed result stays unread on the
          # connection (abandon_results! only discards *further* result sets,
          # not the remainder of this one), so the connection must not be used
          # again -- see run_read_only.
          truncated = true
          break
        end

        rows << truncated_row
        result_bytes += row_bytes
      end

      {
        available: true,
        columns: columns.presence || [],
        rows: rows,
        row_count: rows.length,
        truncated: truncated
      }
    end

    # A truncated SELECT leaves the unread rest of its streamed result on the
    # connection, and MySQL rejects any further command there with "Commands
    # out of sync" -- which replaced every truncated result with that error.
    # The transaction is read-only and the connection is closed right after
    # (with_client), which discards it, so the ROLLBACK is skipped then, and
    # never allowed to mask the query's own outcome otherwise.
    def run_read_only(client, statement, limit)
      client.query("START TRANSACTION READ ONLY")
      transaction_open = true
      payload = run_select(client, statement, limit)
      transaction_open = false if payload[:truncated]
      payload
    ensure
      rollback_quietly(client) if transaction_open
    end

    def rollback_quietly(client)
      client.query("ROLLBACK")
    rescue Mysql2::Error => e
      Rails.logger.warn("[MysqlDbBrowser::QueryExecutor] ROLLBACK after a read-only query failed: #{e.message}")
    end

    def run_write(client, statement)
      client.query(statement)

      {
        available: true,
        columns: [],
        rows: [],
        row_count: client.affected_rows,
        truncated: false,
        affected_rows: client.affected_rows
      }
    end

    # Guards against a slow/unreachable external host hanging a request,
    # same posture as SchemaInspector#mysql_timeout_hint. Only literal
    # SELECT statements get the hint - MySQL's optimizer hint syntax must
    # immediately follow the SELECT keyword, so a `WITH ... SELECT` CTE is
    # left unhinted rather than mangled.
    def mysql_timeout_hint(sql)
      sql.to_s.sub(/\ASELECT\b/i, "SELECT /*+ MAX_EXECUTION_TIME(#{QUERY_TIMEOUT_MS}) */")
    end

    def clamp_limit(value)
      [ [ value.to_i, 1 ].max, MAX_LIMIT ].min
    end

    def truncate_row(row)
      row.map { |value| truncate_value(value) }
    end

    def truncate_value(value)
      return value unless value.is_a?(String)
      return value if value.bytesize <= MAX_VALUE_BYTES

      "#{value.safe_byteslice(0, MAX_VALUE_BYTES)}…"
    end

    def retained_bytes(row)
      row.sum { |key, value| key.to_s.bytesize + value.to_s.bytesize }
    end

    def error_payload(error)
      message = error.message.to_s
      payload = { class: error.class.name, message: message }

      if message.include?("command denied")
        payload[:hint] = "This MySQL user lacks privileges for this statement. Grant the required access and try again."
      elsif message.include?("MAX_EXECUTION_TIME")
        payload[:hint] = "The query exceeded its #{QUERY_TIMEOUT_MS}ms statement timeout. Narrow it with a more selective WHERE clause or LIMIT."
      end

      payload
    end

    def audit!(statement:, read_only:, user:, success:, row_count: nil, error_message: nil, duration_ms: nil)
      audit = QueryAudit.start!(connection: connection, user: user, actor: context&.agent_actor, statement: statement, read_only: read_only)
      if success
        QueryAudit.succeed!(audit, row_count: row_count, duration_ms: duration_ms)
      else
        QueryAudit.fail!(audit, error_message: error_message, duration_ms: duration_ms)
      end
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def elapsed_ms(started_at)
      ((monotonic_now - started_at) * 1000).round
    end
  end
end
