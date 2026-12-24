class AddFailedPhaseToPreviewEnvironments < ActiveRecord::Migration[8.1]
  def up
    add_column :preview_environments, :failed_phase, :string, limit: 32 unless column_exists?(:preview_environments, :failed_phase)
  end

  def down
    remove_column :preview_environments, :failed_phase if column_exists?(:preview_environments, :failed_phase)
  end
end
