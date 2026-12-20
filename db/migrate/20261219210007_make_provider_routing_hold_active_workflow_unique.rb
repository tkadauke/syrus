class MakeProviderRoutingHoldActiveWorkflowUnique < ActiveRecord::Migration[8.1]
  OLD_INDEX = "idx_provider_routing_holds_active_workflow"
  NEW_INDEX = "idx_provider_routing_holds_active_workflow_id"

  def up
    unless column_exists?(:provider_routing_holds, :active_workflow_id)
      add_column :provider_routing_holds, :active_workflow_id, :bigint,
        as: "CASE WHEN status = 'active' THEN workflow_id ELSE NULL END", stored: true
    end
    unless index_exists?(:provider_routing_holds, :active_workflow_id, name: NEW_INDEX)
      add_index :provider_routing_holds, :active_workflow_id, unique: true, name: NEW_INDEX
    end
    remove_index :provider_routing_holds, name: OLD_INDEX if index_exists?(:provider_routing_holds, name: OLD_INDEX)
  end

  def down
    unless index_exists?(:provider_routing_holds, :workflow_id, name: OLD_INDEX)
      add_index :provider_routing_holds, :workflow_id,
        unique: true, where: "status = 'active'", name: OLD_INDEX
    end
    remove_index :provider_routing_holds, name: NEW_INDEX if index_exists?(:provider_routing_holds, name: NEW_INDEX)
    remove_column :provider_routing_holds, :active_workflow_id if column_exists?(:provider_routing_holds, :active_workflow_id)
  end
end
