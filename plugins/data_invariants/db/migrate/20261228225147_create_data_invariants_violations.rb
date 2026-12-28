class CreateDataInvariantsViolations < ActiveRecord::Migration[8.1]
  def up
    create_table :data_invariants_violations, if_not_exists: true do |t|
      t.references :target, null: false, foreign_key: false
      t.references :rule, null: false, foreign_key: false
      t.integer :identity_generation, null: false
      t.string :fingerprint, limit: 64, null: false
      t.text :identity_values, limit: 64.megabytes, null: false
      t.datetime :first_detected_at, null: false
      t.datetime :last_detected_at, null: false
      t.bigint :detection_count, null: false
      t.json :current_evidence, null: false
      t.string :disposition
      t.text :disposition_reason
      t.datetime :disposition_at
      t.datetime :resolved_at
      t.text :resolution_reason
      t.timestamps

      # Both SQLite and MySQL allow multiple NULLs in a unique index.
      t.integer :open_slot, default: 1
      t.index %i[fingerprint open_slot], unique: true
      t.check_constraint "(resolved_at IS NULL AND open_slot IS NOT NULL AND open_slot = 1) OR " \
        "(resolved_at IS NOT NULL AND open_slot IS NULL)", name: "data_invariants_episode_slot"
    end

    create_table :data_invariants_occurrences, if_not_exists: true do |t|
      t.references :violation, null: false, foreign_key: false
      t.references :check, null: false, index: false, foreign_key: false
      t.string :fingerprint, limit: 64, null: false
      t.datetime :detected_at, null: false
      t.json :evidence, null: false
      t.timestamps
      t.index %i[check_id fingerprint], unique: true
    end
  end

  def down
    drop_table :data_invariants_occurrences, if_exists: true
    drop_table :data_invariants_violations, if_exists: true
  end
end
