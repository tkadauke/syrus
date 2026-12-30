class AddIncidentProposalOrigins < ActiveRecord::Migration[8.1]
  def change
    add_column :incident_decision_events, :chat_session_id, :bigint, if_not_exists: true
    add_column :incident_decision_events, :coworker_id, :bigint, if_not_exists: true
    add_column :incident_decision_requests, :replaces_id, :bigint, if_not_exists: true
    add_index :incident_decision_requests, :replaces_id, unique: true, if_not_exists: true
    add_column :incidents, :lead_user_id, :bigint, if_not_exists: true
    add_column :incidents, :intake, :json, if_not_exists: true
  end
end
