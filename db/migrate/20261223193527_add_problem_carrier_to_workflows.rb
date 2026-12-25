class AddProblemCarrierToWorkflows < ActiveRecord::Migration[8.1]
  # The structured carrier for why a Workflow failed: a Problem::Kind code, the
  # evidence that identified it and its provenance. Nullable on purpose: rows
  # written before the columns existed are not backfilled, and nil must not be
  # read as a claim about the failure.
  def up
    add_column :workflows, :problem_code, :string, limit: 100 unless column_exists?(:workflows, :problem_code)
    add_column :workflows, :problem_evidence, :json unless column_exists?(:workflows, :problem_evidence)
    add_column :workflows, :problem_provenance, :string, limit: 32 unless column_exists?(:workflows, :problem_provenance)
  end

  def down
    remove_column :workflows, :problem_provenance if column_exists?(:workflows, :problem_provenance)
    remove_column :workflows, :problem_evidence if column_exists?(:workflows, :problem_evidence)
    remove_column :workflows, :problem_code if column_exists?(:workflows, :problem_code)
  end
end
