class CreateRepositoryPreviewPreferencesAndPanelSources < ActiveRecord::Migration[8.1]
  def up
    create_table :repository_preview_preferences, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false
      t.references :repository, null: false, foreign_key: false
      t.string :mode, null: false, default: "ask", limit: 16
      t.timestamps
    end
    add_index :repository_preview_preferences, [ :user_id, :repository_id ], unique: true,
      name: "idx_repository_preview_preferences_owner", if_not_exists: true

    unless column_exists?(:preview_panels, :source_kind)
      add_column :preview_panels, :source_kind, :string, null: false, default: "mockup", limit: 32
    end
    add_column :preview_panels, :source_path, :string, limit: 1024 unless column_exists?(:preview_panels, :source_path)
    unless column_exists?(:preview_panel_versions, :source_revision)
      add_column :preview_panel_versions, :source_revision, :string, limit: 128
    end
  end

  def down
    remove_column :preview_panel_versions, :source_revision if column_exists?(:preview_panel_versions, :source_revision)
    remove_column :preview_panels, :source_path if column_exists?(:preview_panels, :source_path)
    remove_column :preview_panels, :source_kind if column_exists?(:preview_panels, :source_kind)
    drop_table :repository_preview_preferences if table_exists?(:repository_preview_preferences)
  end
end
