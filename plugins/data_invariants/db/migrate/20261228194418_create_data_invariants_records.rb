class CreateDataInvariantsRecords < ActiveRecord::Migration[8.1]
  def change
    create_table :data_invariants_targets, if_not_exists: true do |t|
      t.string :name, null: false, limit: 120
      t.string :adapter, null: false
      t.bigint :credential_id
      t.timestamps
      t.index :name, unique: true
      t.check_constraint "(adapter = 'syrus' AND credential_id IS NULL) OR " \
                         "(adapter IN ('mysql', 'postgresql') AND credential_id IS NOT NULL AND credential_id > 0)",
                         name: "data_invariants_target_connection"
    end

    create_table :data_invariants_rules, if_not_exists: true do |t|
      t.references :target, null: false, foreign_key: false, index: false
      t.string :name, null: false, limit: 120
      t.boolean :enabled, null: false, default: false
      t.string :severity, null: false, default: "warning"
      t.integer :interval_seconds, null: false, default: 3600
      t.integer :timeout_ms, null: false, default: 5000
      t.integer :max_rows, null: false, default: 100
      t.integer :max_bytes, null: false, default: 65536
      t.json :evidence_columns, null: false
      t.string :job_policy
      t.timestamps
      t.index %i[target_id name], unique: true
      t.check_constraint "severity IN ('info', 'warning', 'critical')", name: "data_invariants_rule_severity"
      t.check_constraint "interval_seconds > 0 AND timeout_ms > 0 AND max_rows > 0 AND max_bytes > 0",
                         name: "data_invariants_rule_limits"
      t.check_constraint "job_policy IN ('root_cause', 'remediation')", name: "data_invariants_rule_job_policy"
    end

    create_table :data_invariants_rule_versions, if_not_exists: true do |t|
      t.references :rule, null: false, foreign_key: false, index: false
      t.integer :number, null: false
      t.text :sql, null: false
      t.json :evaluation, null: false
      t.datetime :created_at, null: false
      t.index %i[rule_id number], unique: true
      t.check_constraint "number > 0 AND length(trim(#{connection.quote_column_name(:sql)})) > 0",
                         name: "data_invariants_version_definition"
    end
  end
end
