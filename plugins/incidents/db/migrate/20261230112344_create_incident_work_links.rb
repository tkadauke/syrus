class CreateIncidentWorkLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_work_links, if_not_exists: true do |t|
      t.references :incident, null: false
      t.string :target_type, null: false
      t.text :target_ref, null: false
      t.string :target_key, null: false
      t.string :relationship, null: false
      t.string :certainty
      t.text :rationale
      t.boolean :show_recovery, default: false, null: false
      t.json :author, null: false
      t.json :removed_by
      t.datetime :removed_at
      t.timestamps
      t.index [:target_type, :target_key, :removed_at], name: "idx_incident_work_backlinks"
    end
  end
end
