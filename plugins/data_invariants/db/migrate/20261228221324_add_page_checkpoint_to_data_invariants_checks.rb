class AddPageCheckpointToDataInvariantsChecks < ActiveRecord::Migration[8.1]
  def up
    add_column :data_invariants_checks, :page_checkpoint, :json unless column_exists?(:data_invariants_checks, :page_checkpoint)
  end

  def down
    remove_column :data_invariants_checks, :page_checkpoint if column_exists?(:data_invariants_checks, :page_checkpoint)
  end
end
