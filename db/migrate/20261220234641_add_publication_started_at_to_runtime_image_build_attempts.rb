class AddPublicationStartedAtToRuntimeImageBuildAttempts < ActiveRecord::Migration[8.1]
  def up
    add_column :runtime_image_build_attempts, :publication_started_at, :datetime unless column_exists?(:runtime_image_build_attempts, :publication_started_at)
  end

  def down
    remove_column :runtime_image_build_attempts, :publication_started_at if column_exists?(:runtime_image_build_attempts, :publication_started_at)
  end
end
