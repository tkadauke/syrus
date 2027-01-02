class CreateIncidentGraphSnapshots < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_graph_snapshots, if_not_exists: true do |t|
      t.references :timeline_entry, null: false, foreign_key: false
      t.integer :version, null: false
      t.json :snapshot, null: false
      t.datetime :created_at, null: false
      t.index [ :timeline_entry_id, :version ], unique: true, name: "incident_graph_version"
    end
  end
end
