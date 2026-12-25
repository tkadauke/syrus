# Investigations of confirmed failures. One row per incident (the unique index
# is the "at most one investigation per incident" rule), recording the
# investigation Job, the typed verdict the agent reported, its one proposed fix
# and what the operator decided. A target also links to the repository fix
# Jobs are filed on.
class CreateMonitorInvestigations < ActiveRecord::Migration[8.1]
  def change
    create_table :monitors_investigations, if_not_exists: true do |t|
      t.references :incident, null: false, index: false
      t.bigint :job_id
      # started, reported or failed.
      t.string :state, null: false, default: "started"
      # product_regression, environment, provider_outage, monitor_defect or inconclusive.
      t.string :verdict
      t.text :summary
      t.json :evidence
      # The one proposed fix: { "kind" => "fix_job" | "monitor_change" | "rollback", ... }.
      t.json :proposal
      # What happened to the proposal: pending, accepted, rejected or filed_automatically.
      t.string :decision
      t.bigint :decided_by_id
      t.datetime :decided_at
      # The Job a fix Job proposal was filed as.
      t.bigint :fix_job_id
      # Why the operator has to decide: inconclusive, failed or rollback_accepted.
      t.string :escalation_reason
      t.datetime :escalated_at
      # started automatically by the alert policy, or by an operator or tool.
      t.string :started_by, null: false, default: "alert_policy"
      # The typed reason a failed investigation failed.
      t.string :failure_code
      t.datetime :reported_at
      t.timestamps
    end
    add_index :monitors_investigations, :incident_id, unique: true, name: "idx_monitors_investigations_one_per_incident", if_not_exists: true
    add_index :monitors_investigations, :job_id, name: "idx_monitors_investigations_by_job", if_not_exists: true

    unless column_exists?(:monitors_targets, :repository_id)
      add_column :monitors_targets, :repository_id, :bigint
    end
  end
end
