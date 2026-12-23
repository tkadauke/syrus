# Landing failures used to be classified from the reason text whenever no code
# was stored (LandingFailureCode.legacy_from_reason). Every current writer
# stores a code, so that read-time fallback is deleted; this stamps the code
# onto rows that predate it so they keep their cooldown / deferral behaviour.
#
# The patterns below are a frozen snapshot of the deleted fallback. They are
# deliberately self-contained: they must not call back into app code that is
# allowed to change.
class BackfillLandingFailureCodesFromReason < ActiveRecord::Migration[8.1]
  START_BLOCKER_PREFIX = "landing start blocked:".freeze
  STALE_RUNTIME_PREFIX = "stale active merge train had no active workflow or work unit".freeze

  REBUILD = [
    /\Amerge_train: base moved .* rebuild required/i,
    /\Amerge_train: missing built base SHA; rebuild required/i,
    /\Amerge_train: members not in :landing \(.*\); rebuild required/i
  ].freeze
  INFRASTRUCTURE = [
    /\bENOSPC\b/i, /No space left on device/i, /Disk quota exceeded/i,
    /database or disk is full/i, /insufficient (?:disk|storage|space)/i, /not enough (?:disk|storage|space)/i
  ].freeze
  TRANSIENT = [
    /No server is currently available to service your request/i,
    /\b50[0234]\b[^\n]*(?:Bad Gateway|Service Unavailable|Gateway Time-?out|Server Error)/i,
    /Octokit::(?:BadGateway|ServiceUnavailable|InternalServerError)/,
    /Octokit::TooManyRequests/, /(?:GitHub|API|installation).*rate limit/i,
    /\bmcp_sidecar_failed\b/i, /\bworker_died\b/i, /already owns lock\b/i,
    /\bECONNRESET\b|\bETIMEDOUT\b|\bEHOSTUNREACH\b/i, /execution expired/i, /prepare command failed/i
  ].freeze

  class MigrationJob < ActiveRecord::Base
    self.table_name = "jobs"
    self.inheritance_column = nil
  end

  class MigrationMergeTrain < ActiveRecord::Base
    self.table_name = "merge_trains"
    self.inheritance_column = nil
  end

  def up
    backfill(MigrationJob, :landing_failure_code, :landing_failure_reason)
    backfill(MigrationMergeTrain, :failure_code, :failure_reason)
  end

  def down
    # The stamped codes are indistinguishable from ones written by current code.
  end

  private

  def backfill(model, code_column, reason_column)
    model.reset_column_information
    return unless model.column_names.include?(code_column.to_s)

    model.where(code_column => [ nil, "" ]).where.not(reason_column => [ nil, "" ]).find_each do |row|
      code = code_for(row.public_send(reason_column))
      row.update_columns(code_column => code) if code
    end
  end

  def code_for(reason)
    text = reason.to_s
    if text.start_with?("no_capable_worker") then "no_capable_worker"
    elsif REBUILD.any? { |pattern| text.match?(pattern) } then "merge_train_rebuild_required"
    elsif text.start_with?(START_BLOCKER_PREFIX) then "landing_start_blocked"
    elsif INFRASTRUCTURE.any? { |pattern| text.match?(pattern) } then "infrastructure_blocker"
    elsif text.match?(/rebase cap reached/i) then "rebase_cap_reached"
    elsif TRANSIENT.any? { |pattern| text.match?(pattern) } then "transient_blocker"
    elsif text.start_with?(STALE_RUNTIME_PREFIX) then "transient_blocker"
    end
  end
end
