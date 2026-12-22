class AddHistoricalRecognitionToAchievements < ActiveRecord::Migration[8.1]
  def up
    # How an unlock came to exist: "event" (a live qualifying event) or
    # "historical" (silently reconstructed from retained records). Historical
    # unlocks are collection-visible but never pending reveals.
    add_column :achievements_unlocks, :award_source, :string, null: false, default: "event" unless column_exists?(:achievements_unlocks, :award_source)
    # When Syrus materialized a historical unlock; unlocked_at keeps the
    # original qualifying time when it could be established.
    add_column :achievements_unlocks, :materialized_at, :datetime unless column_exists?(:achievements_unlocks, :materialized_at)

    # A deliberate per-user replay of a historical unlock. Never created by
    # viewing, and never for users other than the requester.
    create_table :achievements_replays, if_not_exists: true do |t|
      t.bigint :unlock_id, null: false
      t.bigint :user_id, null: false
      t.timestamps
    end
    add_index :achievements_replays, %i[unlock_id user_id], unique: true, name: "idx_achievements_replays_unlock_user" unless index_exists?(:achievements_replays, %i[unlock_id user_id], name: "idx_achievements_replays_unlock_user")
    add_index :achievements_replays, :user_id unless index_exists?(:achievements_replays, :user_id)

    # One row per catalog version: the reconciliation marker.
    create_table :achievements_reconciliations, if_not_exists: true do |t|
      t.string :catalog_version, null: false
      t.string :state, null: false, default: "pending"
      t.datetime :lease_expires_at
      t.datetime :completed_at
      t.json :completed_keys
      t.json :skips
      t.timestamps
    end
    add_index :achievements_reconciliations, :catalog_version, unique: true, name: "idx_achievements_reconciliations_version" unless index_exists?(:achievements_reconciliations, :catalog_version, name: "idx_achievements_reconciliations_version")
  end

  def down
    drop_table :achievements_reconciliations, if_exists: true
    drop_table :achievements_replays, if_exists: true
    remove_column :achievements_unlocks, :materialized_at if column_exists?(:achievements_unlocks, :materialized_at)
    remove_column :achievements_unlocks, :award_source if column_exists?(:achievements_unlocks, :award_source)
  end
end
