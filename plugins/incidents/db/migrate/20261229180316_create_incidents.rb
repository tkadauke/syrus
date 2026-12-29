class CreateIncidents < ActiveRecord::Migration[8.1]
  def change
    create_table :incidents, if_not_exists: true do |t|
      t.string :title, null: false
      t.string :slug, null: false, limit: 120
      t.string :level, null: false
      t.text :impact
      t.text :objective
      t.timestamps
    end

    create_table :incident_repositories, if_not_exists: true do |t|
      t.references :incident, null: false, foreign_key: false, index: false
      t.references :repository, null: false, foreign_key: false
      t.index %i[incident_id repository_id], unique: true
    end

    create_table :incident_slugs, if_not_exists: true do |t|
      t.references :incident, null: false, foreign_key: false
      t.string :slug, null: false, limit: 120, index: { unique: true }
    end
  end
end
