class AddFailureRecordAndRevision < ActiveRecord::Migration[8.1]
  # The failure verdict outlives its diagnostic: RunDiagnostic is pruned by
  # retention, so the Problem evidence is copied onto the classification row,
  # and runs record the app revision that executed them. Both nullable: rows
  # written before the columns existed do not know. No JSON default (MySQL).
  def up
    add_column :run_failure_classifications, :problem_evidence, :json unless column_exists?(:run_failure_classifications, :problem_evidence)
    add_column :runs, :app_revision, :string, limit: 255 unless column_exists?(:runs, :app_revision)
  end

  def down
    remove_column :runs, :app_revision if column_exists?(:runs, :app_revision)
    remove_column :run_failure_classifications, :problem_evidence if column_exists?(:run_failure_classifications, :problem_evidence)
  end
end
