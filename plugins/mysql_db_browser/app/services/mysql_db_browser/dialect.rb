module MysqlDbBrowser
  module Dialect
    class Mysql
      def self.admin = CredentialMaterial::ADMIN_TOOL_NAME
      def self.executor = QueryExecutor
      def self.schema_limit(rows) = rows.size
      def self.query_options(_query, _request) = {}
      def self.quote(name) = SqlIdentifier.quote(name)
      def self.system_schema?(name) = SchemaInspector::SYSTEM_SCHEMAS.include?(name)
      def self.metadata(service, connection, &block)
        service.with_mysql_metadata(connection.id, expected_updated_at: connection.updated_at, &block)
      end
      def self.filters(client) = FilterTreeSqlCompiler::CompilationContext.new(client)
    end

    class Postgresql
      def self.admin = "postgresql.admin"
      def self.executor = PostgresqlExecutor
      def self.schema_limit(_rows) = 1_000
      def self.query_options(query, request)
        binds = query.fetch(:binds, [])
        # Rails removes nulls from parameter arrays. Only recover this positional
        # array from the JSON body, and keep the executor's scalar validation.
        if request.media_type == "application/json" && query.key?(:binds)
          binds = JSON.parse(request.raw_post).dig("mysql_query", "binds")
        end
        { binds:, limit: query.fetch(:limit, QueryExecutor::DEFAULT_LIMIT) }
      end

      def self.quote(name) = %("#{name.to_s.gsub('"', '""')}")
      def self.system_schema?(name) = name == "information_schema" || name.start_with?("pg_")
      def self.filters(client) = PostgresqlFilters.new(client)

      def self.metadata(service, connection)
        service.with_postgresql_browser(connection.id, expected_updated_at: connection.updated_at) { |session| yield PostgresqlCatalog.new(session) }
      end
    end

    def self.for(connection)
      { "mysql" => Mysql, "postgresql" => Postgresql }.fetch(connection.engine)
    end
  end
end
