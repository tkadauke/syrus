module DataInvariants
  class MonitorBridge
    def self.key = :data_invariants
    def self.display_name = "Data Invariants"

    def self.invariant_reports(context)
      return [] unless context.user&.admin? && Syrus::Host::PluginRecords.find_by_name("data_invariants")&.effective_enabled?

      scope = ViewPolicy.new(context.user).violations.unresolved
        .where(target_id: Target.where(adapter: "syrus")).joins(:rule)
        .where(data_invariants_rules: { enabled: true, invalid_reason: nil })
        .where("data_invariants_rules.target_id = data_invariants_violations.target_id")
        .where(disposition: [ nil, "acknowledged", "prevention_claimed" ])
      count, latest = scope.pick(Arel.sql("COUNT(*)"), Arel.sql("MAX(data_invariants_violations.id)"))
      return [] if count.zero?

      rows = scope.order(id: :desc).limit(context.limit).pluck(:id, :rule_id, :first_detected_at,
        :last_detected_at, :detection_count, "data_invariants_rules.severity")
      [ {
        key: key.to_s, title: I18n.t("data_invariants.monitor.title"),
        message: I18n.t("data_invariants.monitor.summary", count: count),
        path: "/data_invariants/violations", count: count, latest: latest,
        violations: rows.map { |row| episode(*row) }
      } ]
    end

    # Episode IDs are safe to display. Database fingerprints, row identities,
    # evidence and SQL stay behind the plugin's own detail permissions.
    def self.episode(id, rule_id, first, last, detections, severity)
      {
        invariant: key.to_s, fingerprint: "#{key}:episode:#{id}",
        severity: severity == "critical" ? "critical" : "warning",
        subject_type: "DataInvariantViolation", subject_id: id,
        message: I18n.t("data_invariants.monitor.episode", id: id, rule: rule_id),
        first_detected_at: first.iso8601, last_detected_at: last.iso8601, detection_count: detections,
        since: first.iso8601, affected_ids: {}, details: { path: "/data_invariants/violations/#{id}", rule_id: rule_id }
      }
    end
    private_class_method :episode
  end
end
