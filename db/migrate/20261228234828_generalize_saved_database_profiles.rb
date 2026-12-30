class GeneralizeSavedDatabaseProfiles < ActiveRecord::Migration[8.1]
  # Keep the physical table and IDs. Existing writers, audit links, grants and
  # encrypted legacy credentials all continue to refer to the same rows.
  def up
    add_column :mysql_connections, :engine, :string, null: false, default: "mysql" unless column_exists?(:mysql_connections, :engine)
    add_column :mysql_connections, :default_schema, :string unless column_exists?(:mysql_connections, :default_schema)
    add_column :mysql_connections, :search_path, :json unless column_exists?(:mysql_connections, :search_path)
    add_column :mysql_connections, :tls_mode, :string unless column_exists?(:mysql_connections, :tls_mode)
  end

  def down
    # Older clients would treat every remaining endpoint as plain MySQL.
    conditions = []
    conditions << "engine <> 'mysql'" if column_exists?(:mysql_connections, :engine)
    %w[default_schema search_path tls_mode].each do |column|
      conditions << "#{column} IS NOT NULL" if column_exists?(:mysql_connections, column)
    end
    if conditions.any? && select_value("SELECT 1 FROM mysql_connections WHERE #{conditions.join(' OR ')} LIMIT 1")
      raise ActiveRecord::IrreversibleMigration, "Profiles use settings that older MySQL clients cannot preserve"
    end

    remove_column :mysql_connections, :tls_mode if column_exists?(:mysql_connections, :tls_mode)
    remove_column :mysql_connections, :search_path if column_exists?(:mysql_connections, :search_path)
    remove_column :mysql_connections, :default_schema if column_exists?(:mysql_connections, :default_schema)
    remove_column :mysql_connections, :engine if column_exists?(:mysql_connections, :engine)
  end
end
