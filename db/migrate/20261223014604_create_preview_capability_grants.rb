class CreatePreviewCapabilityGrants < ActiveRecord::Migration[8.1]
  def up
    return if table_exists?(:preview_capability_grants)

    create_table :preview_capability_grants do |t|
      t.references :user, null: false, foreign_key: true
      t.references :chat_session, null: false, foreign_key: true
      t.references :repository, null: true, foreign_key: true
      t.integer :preview_panel_id, null: false
      t.string :viewer_id, limit: 32
      t.string :capability, null: false, limit: 32
      t.string :scope_key, null: false, limit: 512
      t.string :duration, null: false, limit: 16
      t.datetime :expires_at
      t.datetime :consumed_at
      t.datetime :revoked_at
      t.timestamps
    end

    add_index :preview_capability_grants, [ :user_id, :capability, :duration, :revoked_at ], name: "idx_preview_capability_grants_lookup"
    add_index :preview_capability_grants, [ :preview_panel_id, :viewer_id ], name: "idx_preview_capability_grants_viewer"
  end

  def down
    drop_table :preview_capability_grants if table_exists?(:preview_capability_grants)
  end
end
