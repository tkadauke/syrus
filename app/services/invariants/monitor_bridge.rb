module Invariants
  # Presentation only. The evaluator and recorder never see plugin episodes.
  module MonitorBridge
    LIMIT = 100

    def self.reports(user, limit: LIMIT)
      return [] unless ENV["SYRUS_INVARIANT_MONITOR_BRIDGE"] == "1" && user&.admin?

      context = Syrus::Plugin::Context::InvariantContext.new(user:, limit:)
      Syrus::Plugin::Dispatch.call(:work_policy, :invariant_reports, context)
    end

    def self.alerts(user)
      reports(user, limit: 0).map do |report|
        id = "invariant_violations:#{report.fetch(:key)}"
        SystemAlerts::Alert.new(id:, severity: :warn, title: report.fetch(:title),
          dismissal_key: "#{id}:#{report.fetch(:count)}:#{report.fetch(:latest)}",
          message: ERB::Util.html_escape(report.fetch(:message)), action_steps: [],
          cta: { text: report.fetch(:title), path: report.fetch(:path) })
      end
    end

    def self.append(payload, reports)
      reports.each do |report|
        payload[:ok] = false
        payload[:invariants] << report.slice(:key, :title).merge(
          options: { limit: LIMIT }, violation_count: report.fetch(:count), duration_ms: 0, error: nil
        )
        payload[:violations].concat(report.fetch(:violations))
      end
    end
  end
end
