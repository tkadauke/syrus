module MysqlDbBrowser
  module Dialect
    class Mysql
      def self.quote(name) = SqlIdentifier.quote(name)
      def self.valid_alias?(name) = name.match?(QueryBuilderCompiler::ALIAS_PATTERN)
      def self.executor = QueryExecutor
      def self.query_options(_) = {}
      def self.inspector = SchemaInspector
      def self.admin = CredentialMaterial::ADMIN_TOOL_NAME
      def self.filter_column(column, _) = column
      def self.filter_context(client) = FilterTreeSqlCompiler::CompilationContext.new(client)
    end

    class Postgresql
      def self.quote(name) = %("#{name.to_s.gsub('"', '""')}")
      def self.valid_alias?(name) = name.present? && name.bytesize <= 63 && !name.include?("\0")
      def self.executor = PostgresqlExecutor
      def self.query_options(input)
        { binds: input&.fetch(:binds, []), query_id: input&.[](:query_id), limit: input&.fetch(:limit, QueryExecutor::DEFAULT_LIMIT) }
      end
      def self.inspector = PostgresqlInspector
      def self.admin = "postgresql.admin"
      # LIKE and empty-string checks also work for UUID, enum and JSON columns.
      def self.filter_column(column, bucket) = bucket == "string" ? "#{column}::text" : column
      def self.filter_context(client) = client
    end

    def self.for(connection)
      { "mysql" => Mysql, "postgresql" => Postgresql }.fetch(connection.engine)
    end
  end
end
