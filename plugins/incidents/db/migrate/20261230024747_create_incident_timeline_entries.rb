class CreateIncidentTimelineEntries < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_timeline_entries, if_not_exists: true do |t|
      t.references :incident, index: false, null: false
      t.bigint :parent_id
      t.bigint :user_id, null: false
      t.string :actor_kind, null: false
      t.bigint :coworker_id
      t.bigint :chat_session_id
      t.bigint :run_id
      t.text :body
      t.datetime :occurred_at, null: false
      t.datetime :created_at, null: false
      t.boolean :event, null: false, default: false
      t.boolean :highlighted, null: false, default: false
      t.boolean :suggested, null: false, default: false
      t.integer :lock_version, null: false, default: 0
      t.index %i[incident_id occurred_at id]
      t.index %i[incident_id parent_id id]
    end

    create_table :incident_mentions, if_not_exists: true do |t|
      t.references :timeline_entry, null: false
      t.bigint :user_id, null: false
      t.datetime :created_at, null: false
      t.index %i[user_id timeline_entry_id], unique: true
    end

    create_table :incident_timeline_changes, if_not_exists: true do |t|
      t.references :timeline_entry, null: false
      t.bigint :user_id, null: false
      t.string :actor_kind, null: false
      t.bigint :coworker_id
      t.bigint :chat_session_id
      t.bigint :run_id
      t.string :operation, null: false
      t.text :previous_body
      t.string :reason
      t.datetime :created_at, null: false
    end
  end
end
