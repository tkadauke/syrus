class CreateLiveActivities < ActiveRecord::Migration[8.1]
  def change
    create_table :live_activities, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false
      t.references :job, null: false, foreign_key: false
      t.references :mobile_device, null: false, foreign_key: false
      t.string :activity_id, null: false
      t.string :push_token, null: false
      t.string :server_identifier, null: false
      t.datetime :started_at, null: false
      t.datetime :stale_at, null: false
      t.datetime :ended_at
      t.string :last_state

      t.timestamps
    end

    add_index :live_activities, :activity_id, unique: true unless index_exists?(:live_activities, :activity_id)
    add_index :live_activities, [ :user_id, :ended_at ] unless index_exists?(:live_activities, [ :user_id, :ended_at ])
    add_index :live_activities, [ :job_id, :ended_at ] unless index_exists?(:live_activities, [ :job_id, :ended_at ])
  end
end
