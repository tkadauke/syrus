module Monitors
  # The rule that a version is only saved from a definition that has passed a
  # dry run: a dry run of exactly that definition, against the same target,
  # that passed recently enough for the target to still be what it tried and
  # recorded a non-skipped result for every step enabled during the run.
  module DryRunProof
    VALIDITY = 1.hour

    # nil when a passing dry run exists, otherwise the Refusal to return. The
    # refusal carries the state of the latest dry run of this definition, or
    # "none" when it was never tried.
    def self.call(target:, definition:, now: Time.current)
      runs = Run.dry_runs.where(target_id: target.id, definition_digest: DefinitionDigest.of(definition))
      proved = runs.where(state: "passed", finished_at: (now - VALIDITY)..).includes(:step_results).any? do |run|
        executed_enabled_steps?(run)
      end
      return nil if proved

      Refusal.new(:dry_run_required, latest: runs.order(:id).last&.state || "none")
    end

    def self.executed_enabled_steps?(run)
      finished_at = run.finished_at || Time.current
      definition = run.dry_run_definition
      executed = run.step_results.filter_map do |result|
        [ result.phase, result.step_id ] unless result.outcome == "skipped"
      end.to_set

      %w[steps teardown].all? do |phase|
        definition.fetch(phase, []).all? do |step|
          !StepState.enabled?(step, now: finished_at) || executed.include?([ phase, step["id"] ])
        end
      end
    end
    private_class_method :executed_enabled_steps?
  end
end
