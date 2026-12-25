module Monitors
  # Tells the operators about a confirmed failure (DOC-49 section 10 step 3):
  # an incident that has just opened, and a teardown that failed. Each goes out
  # once, through the host notification API, on the notification channels
  # chosen in the monitor's alert policy, and the in-app notification is
  # created beside them.
  #
  # A flake never reaches here: an incident only opens on a confirmed failure,
  # and a failed run that was repeated and passed opens none. The claim is a
  # stamp written before anything is sent, so a retried callback or a second
  # process cannot send the same alert twice, and an alert that fails to send is
  # not sent again.
  class Alerts
    INCIDENTS_PATH = "/monitors/incidents".freeze

    def self.incident_opened(incident) = new.incident_opened(incident)
    def self.teardown_failed(run) = new.teardown_failed(run)
    def self.investigation_escalated(investigation) = new.investigation_escalated(investigation)
    def self.rollback_accepted(investigation) = new.rollback_accepted(investigation)

    def incident_opened(incident)
      return unless claim(Incident.where(id: incident.id, opened_alerted_at: nil), :opened_alerted_at)

      monitor = incident.monitor
      notify(monitor, kind: "monitor_incident_opened", path: INCIDENTS_PATH,
        key: "incident_opened", monitor: monitor.name, step: incident.step_id, outcome: incident.outcome_code)
    end

    def teardown_failed(run)
      return if run.dry_run? || run.monitor.nil?

      failing = run.failing_teardown_results
      return if failing.empty?
      return unless claim(Run.where(id: run.id, teardown_alerted_at: nil), :teardown_alerted_at)

      notify(run.monitor, kind: "monitor_teardown_failed", path: "/admin/monitors/runs/#{run.id}",
        key: "teardown_failed", monitor: run.monitor.name, step: failing.map(&:step_id).join(", "), outcome: nil)
    end

    # An investigation that could not name a cause, or failed, goes to the
    # operator as a decision. It goes out once and nothing is retried.
    def investigation_escalated(investigation)
      return unless investigation.escalated?
      return unless claim(Investigation.where(id: investigation.id, escalated_at: nil), :escalated_at)

      incident = investigation.incident
      notify(incident.monitor, kind: "monitor_investigation_escalated", path: INCIDENTS_PATH,
        key: "investigation_#{investigation.escalation_reason}", monitor: incident.monitor.name, step: incident.step_id, outcome: incident.outcome_code)
    end

    # Syrus does not roll a deploy back: an accepted rollback tells the operator
    # which deploy to undo.
    def rollback_accepted(investigation)
      proposal = investigation.proposal
      incident = investigation.incident
      notify(incident.monitor, kind: "monitor_rollback_accepted", path: INCIDENTS_PATH,
        key: "rollback_accepted", monitor: incident.monitor.name, step: incident.step_id, outcome: nil,
        revision: proposal["new_revision"], previous: proposal["old_revision"].presence || "-")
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
