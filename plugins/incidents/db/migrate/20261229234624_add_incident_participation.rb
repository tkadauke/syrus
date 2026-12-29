class AddIncidentParticipation < ActiveRecord::Migration[8.1]
  def change
    add_column :incidents, :lead_coworker_id, :bigint, if_not_exists: true

    create_table :incident_subscriptions, if_not_exists: true do |t|
      t.references :incident, null: false, foreign_key: false, index: false
      t.bigint :user_id, null: false
      t.timestamps
      t.index %i[incident_id user_id], unique: true
    end

    create_table :incident_coworker_responders, if_not_exists: true do |t|
      t.references :incident, null: false, foreign_key: false, index: false
      t.bigint :user_id, null: false
      t.bigint :coworker_id, null: false
      t.timestamps
      t.index %i[incident_id coworker_id], unique: true
    end

    create_table :incident_participation_events, if_not_exists: true do |t|
      t.references :incident, null: false, foreign_key: false
      t.string :operation, null: false
      t.bigint :user_id, null: false
      t.string :actor_kind, null: false
      t.bigint :coworker_id
      t.bigint :chat_session_id
      t.bigint :run_id
      t.string :previous_lead
      t.string :target
      t.text :reason
      t.datetime :created_at, null: false
    end
  end
end
