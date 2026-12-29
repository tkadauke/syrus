module CredentialStore
  # Schema grants expose only their own catalog operations. Keep SQL generation
  # here so callers cannot substitute a different statement after authorization.
  class DatabaseConnections::Mysql::MetadataSession
    OPERATIONS = {
      "mysql_db_browser_list_databases" => %i[databases],
      "mysql_db_browser_list_tables" => %i[tables],
      "mysql_db_browser_describe_table" => %i[info columns exists indexes outgoing incoming]
    }.freeze
    STATEMENTS = {
      databases: <<~SQL.squish,
        SELECT SCHEMA_NAME, DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME
        FROM information_schema.SCHEMATA
        ORDER BY SCHEMA_NAME
      SQL
      tables: <<~SQL.squish,
        SELECT TABLE_NAME, TABLE_TYPE, ENGINE, TABLE_ROWS, DATA_LENGTH, INDEX_LENGTH,
        CREATE_TIME, UPDATE_TIME, TABLE_COMMENT
        FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = %{database}
        ORDER BY TABLE_NAME
      SQL
      info: <<~SQL.squish,
        SELECT TABLE_TYPE, ENGINE, TABLE_ROWS, DATA_LENGTH, INDEX_LENGTH, AUTO_INCREMENT,
        CREATE_TIME, UPDATE_TIME, TABLE_COLLATION, TABLE_COMMENT
        FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = %{database} AND TABLE_NAME = %{table}
      SQL
      columns: <<~SQL.squish,
        SELECT COLUMN_NAME, COLUMN_TYPE, DATA_TYPE, IS_NULLABLE, COLUMN_KEY, COLUMN_DEFAULT,
        EXTRA, CHARACTER_MAXIMUM_LENGTH, NUMERIC_PRECISION, NUMERIC_SCALE, COLUMN_COMMENT
        FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = %{database} AND TABLE_NAME = %{table}
        ORDER BY ORDINAL_POSITION
      SQL
      exists: <<~SQL.squish,
        SELECT TABLE_NAME
        FROM information_schema.TABLES
        WHERE TABLE_SCHEMA = %{database} AND TABLE_NAME = %{table}
      SQL
      indexes: <<~SQL.squish,
        SELECT INDEX_NAME, NON_UNIQUE, SEQ_IN_INDEX, COLUMN_NAME, INDEX_TYPE
        FROM information_schema.STATISTICS
        WHERE TABLE_SCHEMA = %{database} AND TABLE_NAME = %{table}
        ORDER BY INDEX_NAME, SEQ_IN_INDEX
      SQL
      outgoing: <<~SQL.squish,
        SELECT CONSTRAINT_NAME, COLUMN_NAME, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
        FROM information_schema.KEY_COLUMN_USAGE
        WHERE TABLE_SCHEMA = %{database} AND TABLE_NAME = %{table}
        AND REFERENCED_TABLE_NAME IS NOT NULL
        ORDER BY CONSTRAINT_NAME, ORDINAL_POSITION
      SQL
      incoming: <<~SQL.squish,
        SELECT CONSTRAINT_NAME, TABLE_NAME, COLUMN_NAME, REFERENCED_COLUMN_NAME
        FROM information_schema.KEY_COLUMN_USAGE
        WHERE REFERENCED_TABLE_SCHEMA = %{database} AND REFERENCED_TABLE_NAME = %{table}
        ORDER BY CONSTRAINT_NAME, ORDINAL_POSITION
      SQL
    }.freeze

    def initialize(session, consumer)
      @session = session
      @operations = consumer == DatabaseConnections::Mysql::ADMIN ? STATEMENTS.keys : OPERATIONS.fetch(consumer, [])
    end

    def inspect = "#<#{self.class.name}>"
    def as_json(*) = {}
    def redact(value) = @session.redact(value)

    def query(operation, database: nil, table: nil)
      raise DatabaseConnections::Unavailable unless @operations.include?(operation)

      sql = format(STATEMENTS.fetch(operation), database: literal(database), table: literal(table))
      yield redact(sql.dup) if block_given?
      @session.query(sql.sub(/\ASELECT /, "SELECT /*+ MAX_EXECUTION_TIME(3000) */ ")).to_a
    end

    private

    # Hex literals keep special characters out of the SQL grammar regardless
    # of the server's backslash escaping mode.
    def literal(value)
      name = value.to_s
      return "'#{name}'" if name.match?(/\A[a-zA-Z0-9_]+\z/)

      "CONVERT(X'#{name.encode('UTF-8').unpack1('H*')}' USING utf8mb4)"
    end
  end
end
