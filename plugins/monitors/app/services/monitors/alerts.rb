module Monitors
  # Opening and teardown alerts have independent claims. Stamp before sending
  # so callback retries cannot deliver twice, even after a channel error.
  class Alerts
    FAILURES_PATH = "/monitors/failures".freeze

    def self.incident_opened(incident) = new.incident_opened(incident)
    def self.teardown_failed(run) = new.teardown_failed(run)
    def self.investigation_escalated(investigation) = new.investigation_escalated(investigation)
    def self.rollback_accepted(investigation) = new.rollback_accepted(investigation)

    def incident_opened(incident)
      return unless claim(Incident.where(id: incident.id, opened_alerted_at: nil), :opened_alerted_at)

      monitor = incident.monitor
      # The persisted kind also indexes existing operator preferences.
      notify(monitor, kind: "monitor_incident_opened", path: FAILURES_PATH,
        key: "incident_opened", monitor: monitor.name, step: incident.step_id, outcome: incident.outcome_code)
    end

    def teardown_failed(run)
      return if run.dry_run? || run.monitor.nil?

      failing = run.failing_teardown_results
      return if failing.empty?
      return unless claim(Run.where(id: run.id, teardown_alerted_at: nil), :teardown_alerted_at)

      notify(run.monitor, kind: "monitor_teardown_failed", path: "/monitors/runs/#{run.id}",
        key: "teardown_failed", monitor: run.monitor.name, step: failing.map(&:step_id).join(", "), outcome: nil)
    end

    # An investigation that was inconclusive or failed is the operator's
    # decision. The investigation's escalation stamp is the claim, so this is
    # only called for the one escalation.
    def investigation_escalated(investigation)
      incident = investigation.incident
      notify(incident.monitor, kind: "monitor_investigation_escalated", path: FAILURES_PATH,
        key: "investigation_#{investigation.escalation_reason}", monitor: incident.monitor.name, step: incident.step_id, outcome: incident.outcome_code)
    end

    # A rollback is never performed by Syrus: accepting one records the
    # decision and this tells the operator to do it.
    def rollback_accepted(investigation)
      incident = investigation.incident
      notify(incident.monitor, kind: "monitor_investigation_escalated", path: FAILURES_PATH,
        key: "rollback_accepted", monitor: incident.monitor.name, step: incident.step_id, outcome: incident.outcome_code,
        revision: investigation.proposal["revision"].to_s)
    end

    private

    # True for exactly the caller that stamped the row.
    def claim(scope, column) = scope.update_all(column => Time.current) == 1

    def notify(monitor, kind:, path:, key:, **values)
      recipients.each do |user|
        I18n.with_locale(user.locale) do
          Syrus::Host::NotificationService.create_for(
            user: user, kind: kind, body: body(key, values), target_path: path, channels: monitor.notification_channels
          )
        end
      rescue StandardError => error
        Rails.logger.error("[Monitors::Alerts] #{kind} for user #{user.id}: #{error.class}: #{error.message}")
      end
    end

    def body(key, values)
      outcome = values[:outcome]
      I18n.t("monitors.alerts.#{key}", **values, outcome: outcome ? I18n.t("monitors.alerts.outcomes.#{outcome}", default: outcome) : nil)
    end

    # The operators: administrators, who are the ones that can open the
    # Monitors pages.
    def recipients = Syrus::Host::Users.where(global_role: "admin")
  end
end
