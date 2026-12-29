class AddJobInstructionsToDataInvariants < ActiveRecord::Migration[8.1]
  def up
    # Legacy intent alone never authorizes filing. Keep it intact for rollback.
    add_column :data_invariants_rules, :job_mode, :string, default: "disabled", null: false, if_not_exists: true
    add_column :data_invariants_rules, :job_settings, :text, limit: 1.megabyte, if_not_exists: true
    add_column :data_invariants_rules, :job_policy_user_id, :bigint, if_not_exists: true
    add_column :data_invariants_job_links, :instructions, :text, limit: 1.megabyte, if_not_exists: true
  end

  def down
    remove_column :data_invariants_job_links, :instructions, if_exists: true
    remove_column :data_invariants_rules, :job_policy_user_id, if_exists: true
    remove_column :data_invariants_rules, :job_settings, if_exists: true
    remove_column :data_invariants_rules, :job_mode, if_exists: true
  end
end
