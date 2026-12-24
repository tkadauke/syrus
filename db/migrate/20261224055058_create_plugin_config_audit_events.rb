class CreatePluginConfigAuditEvents < ActiveRecord::Migration[8.1]
  def up
    create_table :plugin_config_audit_events, if_not_exists: true do |t|
      t.string :plugin_name, null: false, limit: 191
      t.bigint :actor_user_id
      t.string :actor_label, limit: 191
      t.string :source, null: false, limit: 16
      t.json :changed_keys
      t.json :old_values
      t.json :new_values
      t.datetime :occurred_at, null: false
      t.datetime :created_at, null: false
    end
    unless index_exists?(:plugin_config_audit_events, %i[plugin_name occurred_at], name: "idx_plugin_cfg_audit_plugin_time")
      add_index :plugin_config_audit_events, %i[plugin_name occurred_at], name: "idx_plugin_cfg_audit_plugin_time"
    end
    unless index_exists?(:plugin_config_audit_events, :occurred_at, name: "idx_plugin_cfg_audit_time")
      add_index :plugin_config_audit_events, :occurred_at, name: "idx_plugin_cfg_audit_time"
    end
  end

  def down
    drop_table :plugin_config_audit_events, if_exists: true
  end
end
