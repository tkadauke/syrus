class CreateDataInvariantsViewGrantsAndJobLinks < ActiveRecord::Migration[8.1]
  def up
    create_table :data_invariants_view_grants, if_not_exists: true do |t|
      t.bigint :user_id, null: false
      t.references :rule, null: false, foreign_key: false
      t.string :resource, null: false, limit: 32
      t.timestamps
      t.index %i[user_id resource rule_id], unique: true
    end

    create_table :data_invariants_job_links, if_not_exists: true do |t|
      t.references :violation, null: false, index: false, foreign_key: false
      t.bigint :job_id, null: false
      t.timestamps
      t.index %i[violation_id job_id], unique: true
    end
  end

  def down
    drop_table :data_invariants_job_links, if_exists: true
    drop_table :data_invariants_view_grants, if_exists: true
  end
end
