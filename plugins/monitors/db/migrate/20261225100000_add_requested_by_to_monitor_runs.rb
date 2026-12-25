# The user a dry run acts as when it leases credentials, so the Credential
# Store can apply that user's scope visibility.
class AddRequestedByToMonitorRuns < ActiveRecord::Migration[8.1]
  def change
    return if column_exists?(:monitors_runs, :requested_by_user_id)

    add_column :monitors_runs, :requested_by_user_id, :bigint
  end
end
