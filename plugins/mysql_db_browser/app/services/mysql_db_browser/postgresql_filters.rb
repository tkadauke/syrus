module MysqlDbBrowser
  class PostgresqlFilters < FilterTreeSqlCompiler::CompilationContext
    def quote(value) = @client.bind(value.to_s)
    def quote_number(value) = quote(value)
    def quote_time(value) = quote(value.respond_to?(:iso8601) ? value.iso8601 : value)
    def boolean(value) = value ? "TRUE" : "FALSE"

    def column(parts, bucket)
      name = parts.map { |part| Dialect::Postgresql.quote(part) }.join(".")
      bucket == "string" ? "#{name}::text" : name
    end
  end
end
