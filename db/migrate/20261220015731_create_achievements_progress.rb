class CreateAchievementsProgress < ActiveRecord::Migration[8.1]
  def up
    create_table :achievements_progresses, if_not_exists: true do |t|
      t.string :key, null: false
      t.string :owner_key, null: false
      t.integer :value, null: false, default: 0
      t.json :data
      t.timestamps
    end
    add_index :achievements_progresses, %i[key owner_key], unique: true,
      name: "idx_achievements_progress_key_owner" unless index_exists?(:achievements_progresses, %i[key owner_key], name: "idx_achievements_progress_key_owner")

    create_table :achievements_observations, if_not_exists: true do |t|
      t.string :key, null: false
      t.string :owner_key, null: false
      t.string :event_key, null: false
      t.timestamps
    end
    add_index :achievements_observations, %i[key owner_key event_key], unique: true,
      name: "idx_achievements_observation_identity" unless index_exists?(:achievements_observations, %i[key owner_key event_key], name: "idx_achievements_observation_identity")
  end

  def down
    drop_table :achievements_observations, if_exists: true
    drop_table :achievements_progresses, if_exists: true
  end
end
