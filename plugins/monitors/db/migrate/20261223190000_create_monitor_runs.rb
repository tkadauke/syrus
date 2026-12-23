class CreateMonitorRuns < ActiveRecord::Migration[8.1]
  def change
    create_table :monitors_runs, if_not_exists: true do |t|
      t.references :monitor, null: false, index: false
      t.bigint :monitor_version_id, null: false
      t.string :trigger, null: false
      t.string :state, null: false, default: "queued"
      t.string :target_revision
      t.bigint :repeat_of_run_id
      # Holds the monitor's id while the run is queued or running and is NULL
      # once it ends. The unique index lets the database refuse a second
      # in-flight run of one monitor.
      t.bigint :in_flight_monitor_id
      t.json :required_capabilities, null: false
      t.string :worker_hostname
      t.string :interruption_reason
      t.string :cancellation_reason
      t.datetime :queued_at, null: false
      t.datetime :started_at
      t.datetime :finished_at
      t.datetime :last_heartbeat_at
      t.datetime :cancel_requested_at
      t.timestamps
    end
    add_index :monitors_runs, :in_flight_monitor_id, unique: true, name: "idx_monitors_runs_one_in_flight", if_not_exists: true
    add_index :monitors_runs, %i[monitor_id created_at], name: "idx_monitors_runs_by_monitor", if_not_exists: true
    add_index :monitors_runs, %i[state worker_hostname], name: "idx_monitors_runs_state_worker", if_not_exists: true

    create_table :monitors_step_results, if_not_exists: true do |t|
      t.references :run, null: false, index: false
      t.string :step_id, null: false
      t.string :phase, null: false, default: "steps"
      t.integer :position, null: false
      t.string :outcome, null: false
      t.json :fields, null: false
      t.integer :duration_ms, null: false, default: 0
      t.datetime :started_at
      t.timestamps
    end
    add_index :monitors_step_results, %i[run_id phase step_id], unique: true, name: "idx_monitors_step_results_step", if_not_exists: true
    add_index :monitors_step_results, %i[run_id position], name: "idx_monitors_step_results_order", if_not_exists: true

    create_table :monitors_artifacts, if_not_exists: true do |t|
      t.references :step_result, null: false, index: true
      t.string :kind, null: false
      t.string :content_type
      t.text :content, limit: 16.megabytes
      t.binary :payload_blob, limit: 16.megabytes
      t.integer :byte_size, null: false, default: 0
      t.timestamps
    end

    unless column_exists?(:monitors_monitors, :skipped_runs_count)
      add_column :monitors_monitors, :skipped_runs_count, :integer, null: false, default: 0
    end
    unless column_exists?(:monitors_monitors, :last_skipped_at)
      add_column :monitors_monitors, :last_skipped_at, :datetime
    end
  end
end
