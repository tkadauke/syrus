class CreatePreviewCapabilityGrants < ActiveRecord::Migration[8.1]
  def up
    create_table :preview_capability_grants, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false
      t.references :chat_session, null: false, foreign_key: false
      t.references :repository, null: true, foreign_key: false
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

    add_index :preview_capability_grants, [ :user_id, :capability, :duration, :revoked_at ], name: "idx_preview_capability_grants_lookup", if_not_exists: true
    add_index :preview_capability_grants, [ :preview_panel_id, :viewer_id ], name: "idx_preview_capability_grants_viewer", if_not_exists: true
  end

  def down
    drop_table :preview_capability_grants if table_exists?(:preview_capability_grants)
  end
end
