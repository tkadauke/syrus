# Alerts go out once. An incident claims its opening alert, and a run claims
# its teardown-failure alert, by stamping these columns before anything is sent.
class AddAlertClaimsToMonitors < ActiveRecord::Migration[8.1]
  def change
    unless column_exists?(:monitors_incidents, :opened_alerted_at)
      add_column :monitors_incidents, :opened_alerted_at, :datetime
    end
    unless column_exists?(:monitors_runs, :teardown_alerted_at)
      add_column :monitors_runs, :teardown_alerted_at, :datetime
    end
  end
end
