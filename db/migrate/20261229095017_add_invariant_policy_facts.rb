class AddInvariantPolicyFacts < ActiveRecord::Migration[8.1]
  def change
    add_column :run_diagnostics, :failure_fingerprint_v1, :string, limit: 16, if_not_exists: true
    add_column :run_failure_classifications, :failure_fingerprint_v1, :string, limit: 16, if_not_exists: true
    add_column :jobs, :landing_queue_lock_key, :string, if_not_exists: true
  end
end
