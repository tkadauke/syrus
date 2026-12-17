class RenameCognitionMemoryToCognitumMemory < ActiveRecord::Migration[8.1]
  LEGACY_PROVIDER = "cognition"
  PROVIDER = "cognitum"
  LEGACY_PLUGIN = "cognition_memory"
  PLUGIN = "cognitum_memory"

  def up
    update_key(:users, :memory_store_provider, LEGACY_PROVIDER, PROVIDER)
    update_key(:connected_accounts_accounts, :provider, LEGACY_PROVIDER, PROVIDER)
    update_key(:connected_accounts_oauth_states, :provider, LEGACY_PROVIDER, PROVIDER)
    update_key(:connected_accounts_provider_configs, :provider_key, LEGACY_PROVIDER, PROVIDER)
    migrate_plugin_record(LEGACY_PLUGIN, PLUGIN)
  end

  def down
    update_key(:users, :memory_store_provider, PROVIDER, LEGACY_PROVIDER)
    update_key(:connected_accounts_accounts, :provider, PROVIDER, LEGACY_PROVIDER)
    update_key(:connected_accounts_oauth_states, :provider, PROVIDER, LEGACY_PROVIDER)
    update_key(:connected_accounts_provider_configs, :provider_key, PROVIDER, LEGACY_PROVIDER)
    migrate_plugin_record(PLUGIN, LEGACY_PLUGIN)
  end

  private

  def update_key(table, column, from, to)
    return unless table_exists?(table) && column_exists?(table, column)

    quoted_table = connection.quote_table_name(table)
    quoted_column = connection.quote_column_name(column)
    execute <<~SQL.squish
      UPDATE #{quoted_table}
      SET #{quoted_column} = #{connection.quote(to)}
      WHERE #{quoted_column} = #{connection.quote(from)}
    SQL
  end

  def migrate_plugin_record(from, to)
    return unless table_exists?(:plugin_records)

    table = connection.quote_table_name(:plugin_records)
    source = connection.select_one("SELECT * FROM #{table} WHERE name = #{connection.quote(from)}")
    return unless source

    target = connection.select_one("SELECT id FROM #{table} WHERE name = #{connection.quote(to)}")
    unless target
      update_key(:plugin_records, :name, from, to)
      return
    end

    preserved_columns = %w[enabled config ever_enabled]
    assignments = preserved_columns.filter_map do |column|
      next unless source.key?(column) && column_exists?(:plugin_records, column)

      "#{connection.quote_column_name(column)} = #{connection.quote(source.fetch(column))}"
    end
    execute "UPDATE #{table} SET #{assignments.join(', ')} WHERE id = #{connection.quote(target.fetch('id'))}" if assignments.any?
    execute "DELETE FROM #{table} WHERE id = #{connection.quote(source.fetch('id'))}"
  end
end
