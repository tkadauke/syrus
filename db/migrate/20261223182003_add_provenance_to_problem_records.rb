class AddProvenanceToProblemRecords < ActiveRecord::Migration[8.1]
  # How a Problem was identified: structured (exit status, exception class,
  # vendor error field, a declared code), text_fallback (a source adapter had
  # only text to read) or inferred (a consumer guessed it later). Nullable on
  # purpose: rows written before the column existed do not know, and nil must
  # not be read as a claim of structure.
  def up
    add_column :run_diagnostics, :problem_provenance, :string, limit: 32 unless column_exists?(:run_diagnostics, :problem_provenance)
    add_column :run_failure_classifications, :provenance, :string, limit: 32 unless column_exists?(:run_failure_classifications, :provenance)
  end

  def down
    remove_column :run_failure_classifications, :provenance if column_exists?(:run_failure_classifications, :provenance)
    remove_column :run_diagnostics, :problem_provenance if column_exists?(:run_diagnostics, :problem_provenance)
  end
end
