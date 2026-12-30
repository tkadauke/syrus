class CreateIncidentMedia < ActiveRecord::Migration[8.1]
  def change
    create_table :incident_media, if_not_exists: true do |t|
      t.references :timeline_entry, null: false, index: { unique: true }
      t.string :upload_key, null: false, index: { unique: true }
      t.string :fingerprint
    end
  end
end
