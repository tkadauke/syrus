require "pg_query"

module CredentialStore
  class DatabaseConnections::Postgresql::BrowserSession < DatabaseConnections::Session
    # These functions execute SQL supplied as data, outside the parsed tree.
    SQL_WRAPPERS = %w[query_to_xml query_to_xmlschema query_to_xml_and_xmlschema ts_stat].freeze

    # The parser checks the entire tree, including writable CTEs and subqueries.
    # The server transaction remains authoritative for views and stored routines.
    def self.read?(sql)
      return false unless sql.is_a?(String) && !sql.include?("\0")

      parsed = PgQuery.parse(sql)
      return false unless parsed.tree.stmts.size == 1

      root = parsed.tree.stmts.first.stmt
      if root.explain_stmt
        return false unless root.explain_stmt.options.empty?

        root = root.explain_stmt.query
      end
      return false unless root.select_stmt

      parsed.walk! do |node|
        next unless node.is_a?(PgQuery::Node)
        return false if node.insert_stmt || node.update_stmt || node.delete_stmt || node.merge_stmt
        return false if node.select_stmt&.into_clause || node.locking_clause
        if node.func_call
          name = node.func_call.funcname.last.string.sval.downcase
          return false if SQL_WRAPPERS.include?(name)
          return false if name == "ts_rewrite" && node.func_call.args.size == 2
          return false if name.match?(/\A(?:pg_|lo_|dblink|set_config\z|nextval\z|setval\z)/i)
        end
      end
      true
    rescue PgQuery::ParseError
      false
    end

    def initialize(client, password, check)
      super(client, check)
      @password = password
    end

    def release
      @password = nil
      super
    end

    def redact(text)
      @password.present? ? text.gsub(@password, "[credential redacted]") : text
    end

    # A short read abandons this socket. Cancel before closing so a server
    # still computing the next row does not wait for statement_timeout.
    def stream(sql, binds, cancelled: nil)
      raise DatabaseConnections::Unavailable unless self.class.read?(sql)
      budget = [ authorize!, DatabaseConnections::TIMEOUT ].min
      Timeout.timeout(budget) do
        @client.send_query_params(sql, binds.map { |value| typed_bind(value) })
        pending = true
        @client.set_single_row_mode
        loop do
          if cancelled
            until @client.block(0.2)
              raise Timeout::Error if cancelled.call
            end
          end
          result = @client.get_result
          break unless result

          begin
            result.check
            yield result.fields, result.ntuples.positive? ? result.values.first : nil
          ensure
            result.clear
          end
        end
        pending = false
      ensure
        @client.cancel if pending
      end
    rescue PG::QueryCanceled, Timeout::Error
      raise DatabaseConnections::Unavailable, I18n.t("credential_store.pg_timeout"), cause: nil
    rescue PG::Error
      raise DatabaseConnections::Unavailable, I18n.t("credential_store.pg_failed"), cause: nil
    end

    private

    # Use PostgreSQL's built-in bool, int8 and numeric OIDs. Leave text
    # and NULL unspecified so the target column can infer UUIDs, dates, etc.
    BIND_TYPES = { TrueClass => 16, FalseClass => 16, Integer => 20, Float => 1700 }.freeze

    def typed_bind(value)
      oid = BIND_TYPES[value.class]
      oid ? { value: value.to_s, type: oid, format: 0 } : value
    end
  end
end
