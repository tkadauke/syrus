class AddLifecycleToDataInvariantsRules < ActiveRecord::Migration[8.1]
  def up
    table = :data_invariants_rules
    add_column table, :invalid_reason, :json unless column_exists?(table, :invalid_reason)
    add_column table, :pending_cursor, :json unless column_exists?(table, :pending_cursor)
    add_column table, :active_version_id, :bigint unless column_exists?(table, :active_version_id)

    # Older rules with check history may already be suspended with a live cursor.
    execute <<~SQL
      UPDATE data_invariants_rules
      SET active_version_id = (
        SELECT id FROM data_invariants_rule_versions
        WHERE rule_id = data_invariants_rules.id ORDER BY number DESC LIMIT 1
      )
      WHERE active_version_id IS NULL AND (enabled = #{connection.quoted_true} OR EXISTS (
        SELECT 1 FROM data_invariants_checks
        WHERE rule_id = data_invariants_rules.id AND started_at IS NOT NULL
      ))
    SQL
  end

  def down
    %i[active_version_id invalid_reason pending_cursor].each do |column|
      remove_column :data_invariants_rules, column if column_exists?(:data_invariants_rules, column)
    end
  end
end
