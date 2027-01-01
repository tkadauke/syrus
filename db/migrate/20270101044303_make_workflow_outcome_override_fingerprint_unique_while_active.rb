# An override invalidated before it took effect (its resume was refused, or
# its evidence went stale) must not stop the same failure from being
# overridden again. Only an override that is still live claims its
# fingerprint; invalidated ones stay for the audit trail.
class MakeWorkflowOutcomeOverrideFingerprintUniqueWhileActive < ActiveRecord::Migration[8.1]
  OLD_INDEX = "idx_workflow_outcome_overrides_fingerprint"
  NEW_INDEX = "idx_workflow_outcome_overrides_active_fingerprint"
  LOOKUP_INDEX = "idx_workflow_outcome_overrides_fingerprint_lookup"

  def up
    unless column_exists?(:workflow_outcome_overrides, :active_fingerprint_digest)
      add_column :workflow_outcome_overrides, :active_fingerprint_digest, :string,
        as: "CASE WHEN invalidation_cause IS NULL THEN fingerprint_digest ELSE NULL END", stored: true
    end
    unless index_exists?(:workflow_outcome_overrides, :active_fingerprint_digest, name: NEW_INDEX)
      add_index :workflow_outcome_overrides, :active_fingerprint_digest, unique: true, name: NEW_INDEX
    end
    unless index_exists?(:workflow_outcome_overrides, :fingerprint_digest, name: LOOKUP_INDEX)
      add_index :workflow_outcome_overrides, :fingerprint_digest, name: LOOKUP_INDEX
    end
    remove_index :workflow_outcome_overrides, name: OLD_INDEX if index_exists?(:workflow_outcome_overrides, name: OLD_INDEX)
  end

  def down
    unless index_exists?(:workflow_outcome_overrides, :fingerprint_digest, name: OLD_INDEX)
      add_index :workflow_outcome_overrides, :fingerprint_digest, unique: true, name: OLD_INDEX
    end
    remove_index :workflow_outcome_overrides, name: LOOKUP_INDEX if index_exists?(:workflow_outcome_overrides, name: LOOKUP_INDEX)
    remove_index :workflow_outcome_overrides, name: NEW_INDEX if index_exists?(:workflow_outcome_overrides, name: NEW_INDEX)
    if column_exists?(:workflow_outcome_overrides, :active_fingerprint_digest)
      remove_column :workflow_outcome_overrides, :active_fingerprint_digest
    end
  end
end
