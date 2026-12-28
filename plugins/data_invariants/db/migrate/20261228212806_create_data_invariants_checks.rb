class CreateDataInvariantsChecks < ActiveRecord::Migration[8.1]
  def up
    unless column_exists?(:data_invariants_targets, :max_concurrent_checks)
      add_column :data_invariants_targets, :max_concurrent_checks, :integer, default: 1, null: false
    end
    unless column_exists?(:data_invariants_targets, :max_pending_checks)
      add_column :data_invariants_targets, :max_pending_checks, :integer, default: 20, null: false
    end
    create_table :data_invariants_checks, if_not_exists: true do |t|
      t.references :rule, null: false, index: false, foreign_key: false
      t.references :rule_version, null: false, foreign_key: false
      t.references :target, null: false, index: false, foreign_key: false
      t.bigint :user_id
      t.string :trigger_kind, null: false
      t.string :state, null: false, default: "queued"
      t.datetime :scheduled_at, null: false
      t.datetime :started_at
      t.datetime :finished_at
      t.datetime :server_time
      t.json :cursor_lower
      t.json :cursor_upper
      t.json :observations
      t.json :failure
      t.integer :pages_completed, null: false, default: 0
      t.integer :rows_processed, null: false, default: 0
      t.bigint :bytes_processed, null: false, default: 0
      t.integer :violation_count, null: false, default: 0
      t.timestamps
      t.index %i[rule_id trigger_kind id]
      t.index %i[target_id state]
      t.index %i[state updated_at]
    end
  end

  def down
    drop_table :data_invariants_checks, if_exists: true
    remove_column :data_invariants_targets, :max_pending_checks if column_exists?(:data_invariants_targets, :max_pending_checks)
    remove_column :data_invariants_targets, :max_concurrent_checks if column_exists?(:data_invariants_targets, :max_concurrent_checks)
  end
end
