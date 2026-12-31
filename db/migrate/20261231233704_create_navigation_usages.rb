class CreateNavigationUsages < ActiveRecord::Migration[8.1]
  def change
    create_table :navigation_usages, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false, index: false
      t.string :owner, null: false
      t.string :target_id, limit: 400, null: false
      t.string :parent_id, limit: 400
      t.float :visits, null: false, default: 0
      t.float :selections, null: false, default: 0
      t.datetime :last_visited_at
      t.datetime :last_selected_at
      t.timestamps

      t.index [ :user_id, :target_id ], unique: true
      t.index [ :user_id, :updated_at ]
    end
  end
end
