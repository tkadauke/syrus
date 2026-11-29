class CreateLiveActivities < ActiveRecord::Migration[8.1]
  def change
    create_table :live_activities do |t|
      t.references :user, null: false, foreign_key: true
      t.references :job, null: false, foreign_key: true
      t.references :mobile_device, null: false, foreign_key: true
      t.string :activity_id
      t.string :push_token
      t.string :server_identifier
      t.datetime :started_at
      t.datetime :stale_at
      t.datetime :ended_at
      t.string :last_state

      t.timestamps
    end

    add_index :live_activities, :activity_id, unique: true
    add_index :live_activities, [ :user_id, :ended_at ]
    add_index :live_activities, [ :job_id, :ended_at ]
  end
end
