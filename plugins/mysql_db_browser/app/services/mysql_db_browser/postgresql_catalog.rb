module MysqlDbBrowser
  class PostgresqlCatalog
    TABLES = <<~SQL.squish
      SELECT t.table_name, t.table_type, c.reltuples::bigint AS table_rows,
             pg_catalog.obj_description(c.oid, 'pg_class') AS table_comment
      FROM information_schema.tables t
      JOIN pg_catalog.pg_namespace n ON n.nspname = t.table_schema
      JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = t.table_name
      WHERE t.table_schema = $1
    SQL

    FOREIGN_KEYS = <<~SQL.squish
      SELECT fk.conname AS constraint_name, src.relname AS table_name, a.attname AS column_name,
             dst.relname AS referenced_table_name, b.attname AS referenced_column_name
      FROM pg_catalog.pg_constraint fk
      JOIN pg_catalog.pg_class src ON src.oid = fk.conrelid
      JOIN pg_catalog.pg_class dst ON dst.oid = fk.confrelid
      JOIN pg_catalog.pg_namespace n ON n.oid = src.relnamespace AND n.oid = dst.relnamespace
      CROSS JOIN LATERAL pg_catalog.generate_subscripts(fk.conkey, 1) AS k(i)
      JOIN pg_catalog.pg_attribute a ON a.attrelid = src.oid AND a.attnum = fk.conkey[k.i]
      JOIN pg_catalog.pg_attribute b ON b.attrelid = dst.oid AND b.attnum = fk.confkey[k.i]
      WHERE fk.contype = 'f' AND n.nspname = $1
    SQL

    STATEMENTS = {
      databases: "SELECT schema_name FROM information_schema.schemata ORDER BY schema_name LIMIT 1001",
      tables: "#{TABLES} ORDER BY t.table_name LIMIT 501",
      info: "#{TABLES} AND t.table_name = $2",
      exists: "#{TABLES} AND t.table_name = $2",
      columns: <<~SQL.squish,
        SELECT col.column_name, col.data_type, col.is_nullable, col.column_default,
               col.character_maximum_length, col.numeric_precision, col.numeric_scale,
               pg_catalog.format_type(a.atttypid, a.atttypmod) AS column_type,
               pg_catalog.col_description(c.oid, a.attnum) AS column_comment,
               CASE WHEN EXISTS (SELECT 1 FROM pg_catalog.pg_index p
                    WHERE p.indrelid = c.oid AND p.indisprimary AND a.attnum = ANY(p.indkey))
                    THEN 'PRI' END AS column_key
        FROM information_schema.columns col
        JOIN pg_catalog.pg_namespace n ON n.nspname = col.table_schema
        JOIN pg_catalog.pg_class c ON c.relnamespace = n.oid AND c.relname = col.table_name
        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attname = col.column_name
        WHERE col.table_schema = $1 AND col.table_name = $2 ORDER BY col.ordinal_position LIMIT 1001
      SQL
      indexes: <<~SQL.squish,
        SELECT idx.relname AS index_name, (NOT i.indisunique)::int AS non_unique,
               am.amname AS index_type, k.pos AS seq_in_index,
               COALESCE(a.attname::text, pg_catalog.pg_get_indexdef(idx.oid, k.pos::int, true)) AS column_name
        FROM pg_catalog.pg_index i
        JOIN pg_catalog.pg_class idx ON idx.oid = i.indexrelid
        JOIN pg_catalog.pg_am am ON am.oid = idx.relam
        JOIN pg_catalog.pg_class c ON c.oid = i.indrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        CROSS JOIN LATERAL pg_catalog.unnest(i.indkey) WITH ORDINALITY AS k(num, pos)
        LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = k.num
        WHERE n.nspname = $1 AND c.relname = $2 ORDER BY idx.relname, k.pos LIMIT 16032
      SQL
      outgoing: "#{FOREIGN_KEYS} AND src.relname = $2 ORDER BY fk.conname, k.i LIMIT 501",
      incoming: "#{FOREIGN_KEYS} AND dst.relname = $2 ORDER BY fk.conname, k.i LIMIT 501"
    }.freeze

    def initialize(session)
      @session = session
    end

    delegate :redact, to: :@session

    def query(operation, database:, table:)
      sql = STATEMENTS.fetch(operation)
      yield redact("#{sql} -- #{JSON.generate(schema: database, table: table)}")
      rows = []
      bytes = 0
      @session.stream(sql, [ database, table ].compact) do |fields, row|
        next unless row

        bytes += row.sum { |value| value.to_s.bytesize }
        raise SchemaInspector::Unavailable, "Catalog result too large" if bytes > QueryExecutor::MAX_RESULT_BYTES

        rows << fields.map(&:upcase).zip(row).to_h
      end
      rows
    end
  end
end
