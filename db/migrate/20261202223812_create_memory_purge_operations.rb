class CreateMemoryPurgeOperations < ActiveRecord::Migration[8.1]
  def change
    create_table :memory_purge_operations, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false
      t.string :provider_key, null: false
      t.string :provider_name, null: false
      t.string :state, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.text :last_error
      t.datetime :completed_at
      t.datetime :overridden_at
      t.integer :overridden_by_user_id
      t.text :override_reason

      t.timestamps
    end

    unless index_exists?(:memory_purge_operations, [ :user_id, :provider_key ], name: "index_memory_purges_on_user_and_provider")
      add_index :memory_purge_operations, [ :user_id, :provider_key ], unique: true,
        name: "index_memory_purges_on_user_and_provider"
    end
  end
end
