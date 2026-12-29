class CreateDataInvariantsActionGrants < ActiveRecord::Migration[8.1]
  def up
    create_table :data_invariants_action_grants, if_not_exists: true do |t|
      t.bigint :user_id, null: false
      t.references :target, null: false, foreign_key: false
      t.string :action, null: false, limit: 32
      t.timestamps
      t.index %i[user_id action target_id], unique: true
    end
  end

  def down
    drop_table :data_invariants_action_grants, if_exists: true
  end
end
