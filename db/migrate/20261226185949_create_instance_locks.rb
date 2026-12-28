class CreateInstanceLocks < ActiveRecord::Migration[8.1]
  def up
    create_table :instance_locks, if_not_exists: true do |t|
      t.string :name, null: false, limit: 100
      t.timestamps
    end
    add_index :instance_locks, :name, unique: true, if_not_exists: true
  end

  def down
    drop_table :instance_locks, if_exists: true
  end
end
