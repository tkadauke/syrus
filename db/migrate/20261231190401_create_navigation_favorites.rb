class CreateNavigationFavorites < ActiveRecord::Migration[8.1]
  def change
    create_table :navigation_favorites, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false, index: false
      t.string :owner, null: false
      t.string :target_id, limit: 400, null: false
      t.integer :position, null: false
      t.timestamps

      t.index [ :user_id, :target_id ], unique: true
      t.index [ :user_id, :position ], unique: true
    end
  end
end
