module Monitors
  # A monitor's saved versions, newest first, and the structured diff between
  # any two of them. A version waiting for approval is marked pending; the diff
  # is Monitors::Diff, so a change marked loosening here is the one the rule
  # service holds for approval.
  class VersionList
    def initialize(monitor)
      @monitor = monitor
    end

    def call
      { versions: @monitor.versions.includes(:base_version).order(number: :desc).map { |version| entry(version) } }
    end

    # nil when either number is not a version of the monitor.
    def diff(from_number, to_number)
      from = find(from_number)
      to = find(to_number)
      return nil unless from && to

      result = Diff.call(from.definition, to.definition)
      changes = result.to_summary + monitor_changes(from, to)
      {
        from: entry(from),
        to: entry(to),
        loosening: changes.any? { |change| change["loosening"] },
        changes: changes
      }
    end

    private

    def find(number)
      return nil unless number.to_s.match?(/\A\d+\z/)

      @monitor.versions.find_by(number: number.to_i)
    end

    # Whole-monitor disables do not alter the version's definition. For the
    # directed base-to-version comparison, retain the immutable monitor-state
    # changes recorded when the version was created so an approver can inspect
    # the change they are deciding.
    def monitor_changes(from, to)
      return [] unless to.base_version_id == from.id

      Array(to.changes_summary).select { |change| change["section"] == "monitor" }
    end

    def entry(version)
      {
        number: version.number,
        base_number: version.base_version&.number,
        approval_state: version.approval_state,
        pending: version.pending?,
        approval_blocked: (Refusal.new(:disable_expired).message if version.pending? && version.disable_expired?),
        loosening: version.loosening,
        current: version.current?,
        changes_count: Array(version.changes_summary).size,
        loosening_changes_count: Array(version.changes_summary).count { |change| change["loosening"] },
        decision_reason: version.decision_reason,
        decided_at: version.decided_at&.iso8601,
        created_at: version.created_at&.iso8601
      }
    end
  end
end
