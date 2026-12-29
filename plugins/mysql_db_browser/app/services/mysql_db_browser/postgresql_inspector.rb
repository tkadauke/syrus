module MysqlDbBrowser
  class PostgresqlInspector < SchemaInspector
    # Preserve the browser's database/table payload. A PostgreSQL profile is
    # pinned to a database, so each tree root is a schema in that database.
    class Catalog
      TABLES = <<~SQL
        SELECT table_name, table_type FROM information_schema.tables
        WHERE table_schema = $1
      SQL
      KEYS = <<~SQL
        SELECT k.conname AS constraint_name, src.relname AS table_name, a.attname AS column_name,
               dst.relname AS referenced_table_name, b.attname AS referenced_column_name
        FROM pg_catalog.pg_constraint k
        JOIN pg_catalog.pg_class src ON src.oid = k.conrelid
        JOIN pg_catalog.pg_class dst ON dst.oid = k.confrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = src.relnamespace AND n.oid = dst.relnamespace
        CROSS JOIN LATERAL generate_subscripts(k.conkey, 1) s(i)
        JOIN pg_catalog.pg_attribute a ON a.attrelid = src.oid AND a.attnum = k.conkey[s.i]
        JOIN pg_catalog.pg_attribute b ON b.attrelid = dst.oid AND b.attnum = k.confkey[s.i]
        WHERE k.contype = 'f' AND n.nspname = $1
      SQL
      SQL_BY_OPERATION = {
        databases: "SELECT schema_name FROM information_schema.schemata ORDER BY schema_name LIMIT 501",
        tables: "#{TABLES} ORDER BY table_name LIMIT 501",
        info: "#{TABLES} AND table_name = $2",
        exists: "#{TABLES} AND table_name = $2",
        columns: <<~SQL,
          SELECT column_name, data_type, udt_name AS column_type, is_nullable, column_default,
                 character_maximum_length, numeric_precision, numeric_scale
          FROM information_schema.columns WHERE table_schema = $1 AND table_name = $2
          ORDER BY ordinal_position LIMIT 1001
        SQL
        indexes: <<~SQL,
          SELECT idx.relname AS index_name, (NOT i.indisunique)::int AS non_unique, am.amname AS index_type,
                 key.ordinality AS seq_in_index, coalesce(a.attname, '(expression)') AS column_name
          FROM pg_catalog.pg_index i
          JOIN pg_catalog.pg_class t ON t.oid = i.indrelid
          JOIN pg_catalog.pg_namespace n ON n.oid = t.relnamespace
          JOIN pg_catalog.pg_class idx ON idx.oid = i.indexrelid
          JOIN pg_catalog.pg_am am ON am.oid = idx.relam
          CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY key(num, ordinality)
          LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = t.oid AND a.attnum = key.num
          WHERE n.nspname = $1 AND t.relname = $2 ORDER BY idx.relname, key.ordinality LIMIT 16001
        SQL
        outgoing: "#{KEYS} AND src.relname = $2 ORDER BY k.conname, s.i LIMIT 501",
        incoming: "#{KEYS} AND dst.relname = $2 ORDER BY k.conname, s.i LIMIT 501"
      }.freeze

      def initialize(session)
        @session = session
      end

      delegate :redact, to: :@session

      def query(operation, database:, table:)
        sql = SQL_BY_OPERATION.fetch(operation)
        yield redact("#{sql.strip} -- #{[ database, table ].compact.to_json}")
        rows = []
        bytes = 0
        @session.stream(sql, [ database, table ].compact) do |fields, values|
          next unless values

          bytes += values.sum { |value| value.to_s.bytesize }
          raise Unavailable, I18n.t("mysql_db_browser.pg_limit") if bytes > QueryExecutor::MAX_RESULT_BYTES

          rows << fields.map(&:upcase).zip(values).to_h
        end
        rows
      end
    end

    def databases
      payload = super
      roots = payload.fetch(:databases)
      payload.merge(databases: roots.first(MAX_TABLES), truncated: roots.length > MAX_TABLES)
    end

    private

    def system_schema?(name) = name == "information_schema" || name.start_with?("pg_")

    def with_client
      service = Syrus::Host::DatabaseProfiles.connections(context: credential_context, consumer: tool_name || Dialect::Postgresql.admin)
      raise Unavailable, I18n.t("mysql_db_browser.pg_unavailable") unless service

      missing = nil
      result = service.with_postgresql_browser(connection.id) do |session|
        yield Catalog.new(session)
      rescue NotFound => e
        missing = e
        nil
      end
      raise missing if missing

      result
    rescue Syrus::Host::DatabaseProfiles::Unavailable => e
      raise Unavailable, e.message
    end
  end
end
