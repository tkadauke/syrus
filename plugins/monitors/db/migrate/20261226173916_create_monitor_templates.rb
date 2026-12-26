class CreateMonitorTemplates < ActiveRecord::Migration[8.1]
  def change
    create_table :monitors_templates, if_not_exists: true do |t|
      t.string :name, null: false
      t.bigint :current_version_id
      t.timestamps
    end
    add_index :monitors_templates, :name, unique: true, if_not_exists: true

    create_table :monitors_template_versions, if_not_exists: true do |t|
      t.references :template, null: false, index: false
      t.integer :number, null: false
      t.json :definition, null: false
      t.json :variable_names, null: false
      t.bigint :created_by_user_id
      t.timestamps
    end
    add_index :monitors_template_versions, %i[template_id number], unique: true, name: "idx_monitors_template_versions_number", if_not_exists: true

    add_reference :monitors_monitors, :template, index: true, if_not_exists: true
    add_column :monitors_monitors, :template_variables, :json, null: true, if_not_exists: true
  end
end
