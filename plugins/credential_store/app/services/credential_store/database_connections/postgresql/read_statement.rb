require "pg_query"

module CredentialStore
  class DatabaseConnections::Postgresql::ReadStatement
    # READ ONLY protects persistent data, but does not block session changes,
    # advisory locks or side effects of privileged server functions.
    UNSAFE_FUNCTION = /\A(?:pg_(?:try_)?advisory_.*|pg_sleep.*|pg_notify|pg_(?:cancel|terminate)_backend|set_config|nextval|setval|lo_.*|dblink.*)\z/i

    def self.allowed?(sql)
      return false unless sql.is_a?(String) && sql.bytesize <= 65_535 && !sql.include?("\0")
      return false unless sql.match?(/\A(?:SELECT|WITH|EXPLAIN)\b/i)

      parsed = PgQuery.parse(sql)
      return false unless parsed.tree.stmts.length == 1

      root = parsed.tree.stmts.first.stmt
      if (explain = root.explain_stmt)
        return false unless explain.options.all? { |option| %w[format costs verbose settings].include?(option.def_elem.defname) }

        root = explain.query
      end
      return false unless root.select_stmt

      parsed.walk! do |node|
        next unless node.is_a?(PgQuery::Node)
        return false if node.node.to_s.end_with?("_stmt") && !%i[select_stmt explain_stmt].include?(node.node)
        return false if node.locking_clause || node.select_stmt&.into_clause
        return false if node.func_call && UNSAFE_FUNCTION.match?(node.func_call.funcname.last.string.sval)
      end
      true
    rescue PgQuery::ParseError, Google::Protobuf::ParseError
      false
    end
  end
end
