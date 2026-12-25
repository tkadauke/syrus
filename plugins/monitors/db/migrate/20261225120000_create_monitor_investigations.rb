# Investigations of confirmed failures. An incident has at most one
# investigation (the unique index on incident_id lets the database refuse a
# second), which is recorded here beside the investigation-only Job it runs as.
# A target is linked to the repository its fix Jobs are filed on.
class CreateMonitorInvestigations < ActiveRecord::Migration[8.1]
  def change
    create_table :monitors_investigations, if_not_exists: true do |t|
      t.bigint :incident_id, null: false
      t.bigint :job_id
      # starting (recorded, Job not yet created), running, reported or failed.
      t.string :state, null: false, default: "starting"
      # policy (the monitor's alert policy) or operator (a button or a tool).
      t.string :started_by, null: false
      t.bigint :started_by_user_id
      t.string :verdict
      t.text :summary
      # References to step results and artifacts of the failing run.
      t.json :evidence
      # The one proposed fix, as reported by the investigation.
      t.json :proposal
      # proposed, accepted, rejected or filed_automatically; NULL without one.
      t.string :proposal_state
      t.bigint :proposal_decided_by_id
      t.datetime :proposal_decided_at
      t.text :proposal_decision_reason
      # The fix Job filed from an accepted (or automatic) fix Job proposal.
      t.bigint :filed_job_id
      t.string :failure_reason
      # inconclusive or failed: the operator decides, nothing is retried.
      t.string :escalation_reason
      t.datetime :escalated_at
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
