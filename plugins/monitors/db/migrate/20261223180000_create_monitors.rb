class CreateMonitors < ActiveRecord::Migration[8.1]
  def change
    create_table :monitors_targets, if_not_exists: true do |t|
      t.string :name, null: false
      t.string :base_url, null: false
      t.json :allowed_hosts, null: false
      t.json :credential_refs, null: false
      t.json :revision_source
      t.timestamps
    end
    add_index :monitors_targets, :name, unique: true, if_not_exists: true

    create_table :monitors_monitors, if_not_exists: true do |t|
      t.string :name, null: false
      t.references :target, null: false, index: true
      t.bigint :current_version_id
      t.boolean :enabled, null: false, default: true
      t.string :disabled_reason
      t.datetime :disabled_until
      t.integer :interval_minutes, null: false, default: 5
      t.boolean :after_deploy, null: false, default: false
      t.string :alert_policy, null: false, default: "investigate"
      t.json :notification_channels, null: false
      t.string :product_regression_handling, null: false, default: "offer_fix"
      t.timestamps
    end
    add_index :monitors_monitors, :name, unique: true, if_not_exists: true
    add_index :monitors_monitors, %i[enabled disabled_until], name: "idx_monitors_monitors_disable_expiry", if_not_exists: true

    create_table :monitors_monitor_versions, if_not_exists: true do |t|
      t.references :monitor, null: false, index: false
      t.integer :number, null: false
      t.bigint :base_version_id
      t.json :definition, null: false
      t.string :approval_state, null: false, default: "not_required"
      t.boolean :loosening, null: false, default: false
      t.json :changes_summary, null: false
      t.bigint :created_by_user_id
      t.bigint :decided_by_user_id
      t.datetime :decided_at
      t.string :decision_reason
      t.timestamps
    end
    add_index :monitors_monitor_versions, %i[monitor_id number], unique: true, name: "idx_monitors_versions_number", if_not_exists: true
    add_index :monitors_monitor_versions, %i[monitor_id approval_state], name: "idx_monitors_versions_approval", if_not_exists: true

    create_table :monitors_shared_modules, if_not_exists: true do |t|
      t.string :name, null: false
      t.string :description
      t.bigint :current_version_id
      t.timestamps
    end
    add_index :monitors_shared_modules, :name, unique: true, if_not_exists: true

    create_table :monitors_shared_module_versions, if_not_exists: true do |t|
      t.references :shared_module, null: false, index: false
      t.integer :number, null: false
      t.text :source, null: false
      t.bigint :created_by_user_id
      t.timestamps
    end
    add_index :monitors_shared_module_versions, %i[shared_module_id number], unique: true, name: "idx_monitors_module_versions_number", if_not_exists: true
  end
end
