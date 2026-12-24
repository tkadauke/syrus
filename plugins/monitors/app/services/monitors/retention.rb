module Monitors
  # Enforces the instance's retention settings: artifacts are kept for
  # RunSettings.artifact_retention_days and step results for
  # RunSettings.step_result_retention_days. The run itself stays, so history
  # and pass rates survive. A dry run holds nothing worth keeping beyond the
  # proof it gives a save, so it goes entirely with its results.
  class Retention
    Purged = Data.define(:artifacts, :step_results, :dry_runs)

    BATCH = 500

    def call(now: Time.current)
      artifacts = purge_artifacts(now - RunSettings.artifact_retention_days.days)
      results_cutoff = now - RunSettings.step_result_retention_days.days
      Purged.new(artifacts: artifacts, step_results: purge_step_results(results_cutoff), dry_runs: purge_dry_runs(results_cutoff))
    end

    private

    def purge_artifacts(cutoff)
      total = 0
      loop do
        ids = Artifact.where(created_at: ...cutoff).limit(BATCH).pluck(:id)
        break if ids.empty?

        total += Artifact.where(id: ids).delete_all
      end
      total
    end

    def purge_step_results(cutoff)
      total = 0
      loop do
        ids = StepResult.where(created_at: ...cutoff).limit(BATCH).pluck(:id)
        break if ids.empty?

        Artifact.where(step_result_id: ids).delete_all
        total += StepResult.where(id: ids).delete_all
      end
      total
    end

    def purge_dry_runs(cutoff)
      total = 0
      loop do
        ids = Run.dry_runs.terminal.where(created_at: ...cutoff).limit(BATCH).pluck(:id)
        break if ids.empty?

        result_ids = StepResult.where(run_id: ids).pluck(:id)
        Artifact.where(step_result_id: result_ids).delete_all
        StepResult.where(id: result_ids).delete_all
        total += Run.where(id: ids).delete_all
      end
      total
    end
  end
end
