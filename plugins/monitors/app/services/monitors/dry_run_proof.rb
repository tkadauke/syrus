module Monitors
  # The rule that a version is only saved from a definition that has passed a
  # dry run: a dry run of exactly that definition, against the same target,
  # that passed recently enough for the target to still be what it tried.
  module DryRunProof
    VALIDITY = 1.hour

    # nil when a passing dry run exists, otherwise the Refusal to return. The
    # refusal carries the state of the latest dry run of this definition, or
    # "none" when it was never tried.
    def self.call(target:, definition:, now: Time.current)
      runs = Run.dry_runs.where(target_id: target.id, definition_digest: DefinitionDigest.of(definition))
      return nil if runs.where(state: "passed", finished_at: (now - VALIDITY)..).exists?

      Refusal.new(:dry_run_required, latest: runs.order(:id).last&.state || "none")
    end
  end
end
