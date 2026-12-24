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
<<<<<<< HEAD
      { versions: @monitor.versions.includes(:base_version).order(number: :desc).map { |version| entry(version) } }
=======
      { versions: @monitor.versions.order(number: :desc).map { |version| entry(version) } }
>>>>>>> bb4052a47b (Add Monitors UI: monitor page, history and versions)
    end

    # nil when either number is not a version of the monitor.
    def diff(from_number, to_number)
      from = find(from_number)
      to = find(to_number)
      return nil unless from && to

      result = Diff.call(from.definition, to.definition)
      {
        from: entry(from),
        to: entry(to),
        loosening: result.loosening?,
        changes: result.to_summary
      }
    end

    private

    def find(number)
      return nil unless number.to_s.match?(/\A\d+\z/)

      @monitor.versions.find_by(number: number.to_i)
    end

    def entry(version)
      {
        number: version.number,
        base_number: version.base_version&.number,
        approval_state: version.approval_state,
        pending: version.pending?,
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
