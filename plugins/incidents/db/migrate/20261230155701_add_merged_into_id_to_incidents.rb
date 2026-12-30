class AddMergedIntoIdToIncidents < ActiveRecord::Migration[8.1]
  def change
    add_column :incidents, :merged_into_id, :bigint, if_not_exists: true
    add_index :incidents, :merged_into_id, if_not_exists: true
  end
end
