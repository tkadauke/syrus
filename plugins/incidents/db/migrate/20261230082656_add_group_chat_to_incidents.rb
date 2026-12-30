class AddGroupChatToIncidents < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_chat_links, if_not_exists: true do |t|
      t.references :incident, null: false, index: { unique: true }
      t.bigint :group_id, null: false, index: true
      t.string :actor_kind, null: false
      t.bigint :user_id, null: false
      t.bigint :chat_session_id
      t.bigint :run_id
      t.bigint :coworker_id
      t.string :request_key, null: false
      t.timestamps
    end
    add_column :incident_timeline_entries, :promotion_revision, :string, if_not_exists: true
    add_index :incident_timeline_entries, :promotion_revision, unique: true, if_not_exists: true
  end
end
