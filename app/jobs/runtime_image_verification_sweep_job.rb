class RuntimeImageVerificationSweepJob < ApplicationJob
  queue_as :runtime_image_builds

  # Re-evaluates attestations against the scanner's current vulnerability
  # database. Without a database there is no current version to compare with,
  # so the round is skipped -- nothing is marked verified or unverified on the
  # strength of a missing database -- and the next scheduled sweep tries again.
  # The skip is logged rather than raised: a worker that has not downloaded the
  # database yet is an expected state, not a backend exception every round.
  def perform(database_version = nil)
    database_version ||= current_database_version
    return unless database_version

    RuntimeImageVerificationReevaluationJob.perform_now(database_version: database_version)
  end

  private

  def current_database_version
    RuntimeImages::Verifications::SupplyChainScanner.new.current_database_version
  rescue RuntimeImages::Verifications::SupplyChainScanner::DatabaseUnavailable => e
    Rails.logger.warn("[RuntimeImageVerificationSweepJob] skipped: #{e.message}")
    OperationalLogging.ingest(
      level: "warn",
      source: "runtime_image_verification_sweep_job",
      message: "Runtime image verification sweep skipped: #{e.message}",
      context: { reason: "vulnerability_database_unavailable" }
    )
    nil
  end
end
