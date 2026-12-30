class CreateIncidentDecisions < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_decision_requests, if_not_exists: true do |t|
      t.references :incident, foreign_key: false
      t.string :action, null: false
      t.string :idempotency_key, null: false, index: { unique: true }
      t.string :revision, null: false
      t.json :proposal, null: false
      t.json :audience_preview
      t.text :rationale, null: false
      t.text :evidence, null: false
      t.datetime :created_at, null: false
    end

    create_table :incident_decision_events, if_not_exists: true do |t|
      t.references :decision_request, null: false, foreign_key: false, index: false
      t.boolean :terminal, null: false
      t.string :outcome, null: false
      t.string :actor_kind, null: false
      t.bigint :user_id, null: false
      t.bigint :run_id
      t.text :reason
      t.bigint :result_incident_id, index: true
      t.datetime :created_at, null: false
      t.index %i[decision_request_id terminal], unique: true
    end

    create_table :incident_responders, if_not_exists: true do |t|
      t.references :incident, null: false, foreign_key: false, index: false
      t.bigint :user_id, null: false
      t.timestamps
      t.index %i[incident_id user_id], unique: true
    end
  end
end
