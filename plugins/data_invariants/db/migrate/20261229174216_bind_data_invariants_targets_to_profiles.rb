class BindDataInvariantsTargetsToProfiles < ActiveRecord::Migration[8.1]
  # Binding needs a scoped broker lease, so it runs separately after deployment.
  def up
    add_column :data_invariants_targets, :connection_id, :bigint unless column_exists?(:data_invariants_targets, :connection_id)
    add_column :data_invariants_targets, :replica_connection_id, :bigint unless column_exists?(:data_invariants_targets, :replica_connection_id)
  end

  def down
    remove_column :data_invariants_targets, :replica_connection_id if column_exists?(:data_invariants_targets, :replica_connection_id)
    remove_column :data_invariants_targets, :connection_id if column_exists?(:data_invariants_targets, :connection_id)
  end
end
