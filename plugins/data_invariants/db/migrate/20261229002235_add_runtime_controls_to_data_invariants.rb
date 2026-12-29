class AddRuntimeControlsToDataInvariants < ActiveRecord::Migration[8.1]
  def up
    add_column :data_invariants_targets, :runtime_limits, :json unless column_exists?(:data_invariants_targets, :runtime_limits)
    add_column :data_invariants_targets, :replica_credential_id, :bigint unless column_exists?(:data_invariants_targets, :replica_credential_id)
    add_column :data_invariants_checks, :runtime_usage, :json unless column_exists?(:data_invariants_checks, :runtime_usage)
    add_column :data_invariants_checks, :first_started_at, :datetime unless column_exists?(:data_invariants_checks, :first_started_at)
    unless index_exists?(:data_invariants_checks, [ :target_id, :first_started_at ])
      add_index :data_invariants_checks, [ :target_id, :first_started_at ]
    end
    add_index :data_invariants_checks, :updated_at unless index_exists?(:data_invariants_checks, :updated_at)
  end

  def down
    remove_index :data_invariants_checks, :updated_at if index_exists?(:data_invariants_checks, :updated_at)
    if index_exists?(:data_invariants_checks, [ :target_id, :first_started_at ])
      remove_index :data_invariants_checks, [ :target_id, :first_started_at ]
    end
    remove_column :data_invariants_checks, :first_started_at if column_exists?(:data_invariants_checks, :first_started_at)
    remove_column :data_invariants_checks, :runtime_usage if column_exists?(:data_invariants_checks, :runtime_usage)
    remove_column :data_invariants_targets, :replica_credential_id if column_exists?(:data_invariants_targets, :replica_credential_id)
    remove_column :data_invariants_targets, :runtime_limits if column_exists?(:data_invariants_targets, :runtime_limits)
  end
end
