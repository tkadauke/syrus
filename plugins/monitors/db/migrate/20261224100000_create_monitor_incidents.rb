# Confirmation, flakes and incidents. A failed run is repeated before anyone is
# told: a repeat that passes is a flake (counted per monitor), repeats that fail
# confirm the failure, and a confirmed failure opens or extends an incident.
class CreateMonitorIncidents < ActiveRecord::Migration[8.1]
  def change
    create_table :monitors_incidents, if_not_exists: true do |t|
      t.references :monitor, null: false, index: false
      # Monitor, failing step and outcome code, as "<step id>:<outcome code>".
      t.string :fingerprint, null: false
      t.string :step_id, null: false
      t.string :outcome_code, null: false
      t.string :state, null: false, default: "open"
      # Holds the fingerprint while the incident is open and is NULL once it
      # closes. The unique index lets the database refuse a second open
      # incident for one fingerprint of a monitor.
      t.string :open_fingerprint
      t.bigint :first_run_id, null: false
      t.bigint :last_run_id, null: false
      t.integer :failure_count, null: false, default: 1
      t.integer :consecutive_passes, null: false, default: 0
      t.datetime :opened_at, null: false
      t.datetime :last_failure_at, null: false
      t.datetime :closed_at
      t.datetime :acknowledged_at
      t.bigint :acknowledged_by_id
      t.text :acknowledgement_reason
      t.timestamps
    end
    add_index :monitors_incidents, %i[monitor_id open_fingerprint], unique: true, name: "idx_monitors_incidents_one_open", if_not_exists: true
    add_index :monitors_incidents, %i[monitor_id state opened_at], name: "idx_monitors_incidents_by_monitor", if_not_exists: true

    unless column_exists?(:monitors_monitors, :flake_count)
      add_column :monitors_monitors, :flake_count, :integer, null: false, default: 0
    end
    unless column_exists?(:monitors_monitors, :last_flake_at)
      add_column :monitors_monitors, :last_flake_at, :datetime
    end
    # Set on the first failed run of a confirmation: pending while the repeats
    # are outstanding, then flake or confirmed.
    unless column_exists?(:monitors_runs, :confirmation_state)
      add_column :monitors_runs, :confirmation_state, :string
    end
  end
end
