class AddAgentSlotWaitToRuns < ActiveRecord::Migration[8.1]
  def up
    add_column :runs, :agent_slot_waiting_since, :datetime unless column_exists?(:runs, :agent_slot_waiting_since)
    add_column :runs, :agent_slot_deferred_at, :datetime unless column_exists?(:runs, :agent_slot_deferred_at)
    add_index :runs, [ :state, :agent_slot_deferred_at ], name: "idx_runs_agent_slot_waiters", if_not_exists: true
  end

  def down
    remove_index :runs, name: "idx_runs_agent_slot_waiters", if_exists: true
    remove_column :runs, :agent_slot_deferred_at if column_exists?(:runs, :agent_slot_deferred_at)
    remove_column :runs, :agent_slot_waiting_since if column_exists?(:runs, :agent_slot_waiting_since)
  end
end
