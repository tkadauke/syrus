class AddChainTokenToMaintenanceTasks < ActiveRecord::Migration[8.1]
  def up
    add_column :maintenance_tasks, :chain_token, :integer, default: 0, null: false unless column_exists?(:maintenance_tasks, :chain_token)
  end

  def down
    remove_column :maintenance_tasks, :chain_token if column_exists?(:maintenance_tasks, :chain_token)
  end
end
