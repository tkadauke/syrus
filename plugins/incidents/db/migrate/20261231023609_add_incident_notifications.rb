class AddIncidentNotifications < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_preferences, if_not_exists: true do |t|
      t.bigint :user_id, null: false, index: { unique: true }
      t.json :repository_ids, null: false
      t.json :levels, null: false
      t.json :channels, null: false
      t.timestamps
    end

    create_table :incident_notices, if_not_exists: true do |t|
      t.bigint :incident_id, null: false, index: true
      t.bigint :actor_id, null: false
      t.bigint :decision_request_id
      t.bigint :mention_id
      t.bigint :follow_up_id
      t.string :batch_id, limit: 36
      t.string :topic, null: false
      t.boolean :milestone, null: false, default: false
      t.datetime :created_at, null: false
    end

    create_table :incident_reminder_receipts, if_not_exists: true do |t|
      t.string :identity, null: false, limit: 191, index: { unique: true }
      t.datetime :created_at, null: false
    end
  end
end
