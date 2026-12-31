class CreateApiTokens < ActiveRecord::Migration[8.1]
  INDEX = "index_api_tokens_on_token".freeze

  def up
    unless table_exists?(:api_tokens)
      create_table :api_tokens do |t|
        t.references :user, null: false, foreign_key: true
        t.string :name, null: false
        t.text :token, null: false
        t.datetime :last_used_at
        t.datetime :revoked_at
        t.timestamps
      end
    end

    unless index_exists?(:api_tokens, :token, name: INDEX)
      if connection.adapter_name.downcase.include?("mysql")
        add_index :api_tokens, :token, unique: true, name: INDEX, length: 768
      else
        add_index :api_tokens, :token, unique: true, name: INDEX
      end
    end

    # The existing single token becomes "Default". The stored value is
    # deterministic-encrypted ciphertext and is copied verbatim, so the same
    # plaintext keeps authenticating.
    if column_exists?(:users, :api_token)
      execute <<~SQL.squish
        INSERT INTO api_tokens (user_id, name, token, created_at, updated_at)
        SELECT id, 'Default', api_token, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
        FROM users
        WHERE api_token IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM api_tokens WHERE api_tokens.token = users.api_token)
      SQL
    end
  end

  def down
    drop_table :api_tokens if table_exists?(:api_tokens)
  end
end
