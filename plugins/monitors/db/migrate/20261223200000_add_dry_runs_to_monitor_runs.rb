# A dry run executes an unsaved definition against a target, so it has neither
# a monitor nor a version. It carries the definition it ran, a digest of it and
# its target instead, which is what the rule service checks before it saves a
# version.
class AddDryRunsToMonitorRuns < ActiveRecord::Migration[8.1]
  def change
    change_column_null :monitors_runs, :monitor_id, true
    change_column_null :monitors_runs, :monitor_version_id, true

    unless column_exists?(:monitors_runs, :target_id)
      add_column :monitors_runs, :target_id, :bigint
    end
    unless column_exists?(:monitors_runs, :dry_run_definition)
      add_column :monitors_runs, :dry_run_definition, :json
    end
    unless column_exists?(:monitors_runs, :definition_digest)
      add_column :monitors_runs, :definition_digest, :string
    end

    unless index_exists?(:monitors_runs, %i[target_id definition_digest state], name: "idx_monitors_runs_dry_run_proof")
      add_index :monitors_runs, %i[target_id definition_digest state], name: "idx_monitors_runs_dry_run_proof"
    end
    unless index_exists?(:monitors_runs, %i[trigger created_at], name: "idx_monitors_runs_trigger_created")
      add_index :monitors_runs, %i[trigger created_at], name: "idx_monitors_runs_trigger_created"
    end
  end
end
