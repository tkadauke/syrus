class CreateDataInvariantsFilings < ActiveRecord::Migration[8.1]
  def up
    create_table :data_invariants_filings, if_not_exists: true do |t|
      t.bigint :target_id, null: false
      t.bigint :rule_id, null: false
      t.string :group_key, null: false, limit: 64
      t.string :requested_outcome, null: false, limit: 32
      t.bigint :job_id, null: false
      t.integer :active_slot, default: 1
      t.datetime :completed_at
      t.timestamps
      t.index :job_id, unique: true
      t.index %i[target_id rule_id group_key requested_outcome active_slot], unique: true, name: "unique_active_invariant_filing"
      t.check_constraint "(completed_at IS NULL AND active_slot IS NOT NULL AND active_slot = 1) OR " \
        "(completed_at IS NOT NULL AND active_slot IS NULL)", name: "data_invariants_filing_slot"
    end
    add_column :data_invariants_rules, :pending_filing_check_id, :bigint, if_not_exists: true
    add_column :data_invariants_violations, :resolution_check_id, :bigint, if_not_exists: true
    add_index :data_invariants_job_links, :job_id, if_not_exists: true
  end

  def down
    remove_index :data_invariants_job_links, :job_id, if_exists: true
    remove_column :data_invariants_violations, :resolution_check_id, if_exists: true
    remove_column :data_invariants_rules, :pending_filing_check_id, if_exists: true
    drop_table :data_invariants_filings, if_exists: true
  end
end
