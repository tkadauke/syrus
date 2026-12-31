class CreateUserApiTokens < ActiveRecord::Migration[8.1]
  def change
    create_table :user_api_tokens, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false, index: false
      t.string :name, null: false, limit: 100
      t.string :token_digest, null: false, limit: 64
      t.timestamps
      t.index [ :user_id, :name ], unique: true
      t.index :token_digest, unique: true
    end
  end
end
