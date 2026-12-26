class AddBranchDeletionClaimToJobs < ActiveRecord::Migration[8.1]
  def up
    add_column :jobs, :branch_deletion_claimed_at, :datetime unless column_exists?(:jobs, :branch_deletion_claimed_at)
    add_column :jobs, :branch_deletion_claimed_sha, :string unless column_exists?(:jobs, :branch_deletion_claimed_sha)
    add_column :jobs, :branch_deleted_sha, :string unless column_exists?(:jobs, :branch_deleted_sha)
  end

  def down
    remove_column :jobs, :branch_deleted_sha if column_exists?(:jobs, :branch_deleted_sha)
    remove_column :jobs, :branch_deletion_claimed_sha if column_exists?(:jobs, :branch_deletion_claimed_sha)
    remove_column :jobs, :branch_deletion_claimed_at if column_exists?(:jobs, :branch_deletion_claimed_at)
  end
end
