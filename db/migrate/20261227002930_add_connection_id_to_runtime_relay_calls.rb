class AddConnectionIdToRuntimeRelayCalls < ActiveRecord::Migration[8.1]
  def up
    add_column :runtime_relay_calls, :connection_id, :string unless column_exists?(:runtime_relay_calls, :connection_id)
    add_index :runtime_relay_calls, [ :connection_id, :state ] unless index_exists?(:runtime_relay_calls, [ :connection_id, :state ])
  end

  def down
    remove_index :runtime_relay_calls, [ :connection_id, :state ] if index_exists?(:runtime_relay_calls, [ :connection_id, :state ])
    remove_column :runtime_relay_calls, :connection_id if column_exists?(:runtime_relay_calls, :connection_id)
  end
end
