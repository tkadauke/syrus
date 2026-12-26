class AddSourceIssueClosedAtToJobs < ActiveRecord::Migration[8.1]
  def up
    add_column :jobs, :source_issue_closed_at, :datetime unless column_exists?(:jobs, :source_issue_closed_at)
  end

  def down
    remove_column :jobs, :source_issue_closed_at if column_exists?(:jobs, :source_issue_closed_at)
  end
end
