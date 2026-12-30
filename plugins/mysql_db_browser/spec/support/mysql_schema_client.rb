module MysqlSchemaClient
  def stub_schema_client(unavailable: false, deny_tables: false)
    if unavailable
      allow(Mysql2::Client).to receive(:new).and_raise(Mysql2::Error, "Access denied")
      return
    end

    client = instance_double(Mysql2::Client, close: nil)
    allow(Mysql2::Client).to receive(:new).and_return(client)
    allow(client).to receive(:escape) { |value| Mysql2::Client.escape(value) }
    allow(client).to receive(:query) do |sql, **|
      case sql
      when /information_schema\.SCHEMATA/i
        [ { "SCHEMA_NAME" => "app_prod" } ]
      when /information_schema\.TABLES/i
        raise Mysql2::Error, "command denied" if deny_tables
        next [] unless sql.include?("'app_prod'") && !sql.include?("'missing'")

        [ { "TABLE_NAME" => "users", "ENGINE" => "InnoDB" } ]
      when /information_schema\.COLUMNS/i
        next [] unless sql.include?("'app_prod'") && sql.include?("'users'")

        [ { "COLUMN_NAME" => "id", "DATA_TYPE" => "bigint" } ]
      else
        []
      end
    end
  end
end
