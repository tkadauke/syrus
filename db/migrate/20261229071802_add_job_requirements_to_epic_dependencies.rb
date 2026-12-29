class AddJobRequirementsToEpicDependencies < ActiveRecord::Migration[8.1]
  def change
    add_column :epic_dependencies, :satisfaction_mode, :string, default: "success", null: false, if_not_exists: true
    add_column :epic_dependencies, :required_deployment_stage_name, :string, if_not_exists: true
  end
end
