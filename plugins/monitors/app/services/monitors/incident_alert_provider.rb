module Monitors
  # The operator surface: the open incidents nobody has acknowledged, as an
  # admin banner beside the invariant violations. An acknowledged incident stays
  # on the incidents page but no longer raises the banner.
  class IncidentAlertProvider
    include Syrus::Host::SystemAlertProvider

    def self.system_alerts
      incidents = Incident.opened.where(acknowledged_at: nil).includes(:monitor).order(:opened_at, :id).to_a
      return [] if incidents.empty?

      [ alert(incidents) ]
    rescue ActiveRecord::StatementInvalid
      []
    end

    def self.alert(incidents)
      names = incidents.map { |incident| incident.monitor.name }.uniq
      Syrus::Host::SystemAlert.build(
        id: "monitors_incidents",
        dismissal_key: "monitors_incidents:#{Digest::SHA256.hexdigest(incidents.map(&:id).join(',')).first(16)}",
        severity: :alarm,
        title: I18n.t("monitors.alert.title", count: incidents.size),
        message: ERB::Util.html_escape(I18n.t("monitors.alert.message", count: incidents.size, monitors: names.first(5).join(", "))),
        action_steps: [ ERB::Util.html_escape(I18n.t("monitors.alert.action")) ],
        cta: { text: I18n.t("monitors.alert.cta"), path: "/admin/monitors/incidents" }
      )
    end
  end
end
