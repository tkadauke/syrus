class EnforceUniqueWorkflowOutcomeOverrideFingerprints < ActiveRecord::Migration[8.1]
  INDEX_NAME = "idx_workflow_outcome_overrides_fingerprint"

  def up
    return if index_exists?(:workflow_outcome_overrides, :fingerprint_digest, unique: true, name: INDEX_NAME)

    remove_index :workflow_outcome_overrides, name: INDEX_NAME if index_exists?(:workflow_outcome_overrides, name: INDEX_NAME)
    add_index :workflow_outcome_overrides, :fingerprint_digest, unique: true, name: INDEX_NAME unless index_exists?(:workflow_outcome_overrides, :fingerprint_digest, unique: true, name: INDEX_NAME)
  end

  def down
    return if index_exists?(:workflow_outcome_overrides, [ :gate_kind, :gate_identity, :fingerprint_digest ], name: INDEX_NAME)

    remove_index :workflow_outcome_overrides, name: INDEX_NAME if index_exists?(:workflow_outcome_overrides, name: INDEX_NAME)
    add_index :workflow_outcome_overrides, [ :gate_kind, :gate_identity, :fingerprint_digest ], name: INDEX_NAME unless index_exists?(:workflow_outcome_overrides, [ :gate_kind, :gate_identity, :fingerprint_digest ], name: INDEX_NAME)
  end
end
