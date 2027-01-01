class TrackIncidentGraphPublications < ActiveRecord::Migration[8.1]
  def change
    add_column :incident_timeline_entries, :graph_root_id, :bigint, if_not_exists: true
    add_column :incident_timeline_entries, :graph_revision, :json, if_not_exists: true
    add_column :incident_timeline_entries, :graph_request, :string, limit: 64, if_not_exists: true
    add_index :incident_timeline_entries, :graph_root_id, if_not_exists: true
    add_index :incident_timeline_entries, :graph_request, unique: true, if_not_exists: true
  end
end
