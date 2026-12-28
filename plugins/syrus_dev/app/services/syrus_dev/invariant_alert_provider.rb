module SyrusDev
  # Syrus-developer diagnostics: the invariant monitor's open violations as an
  # admin banner, shown only on instances that enable this plugin. The banner
  # points to the plugin's invariant-violations page for the evidence, both in
  # its action step and its button.
  class InvariantAlertProvider
    include Syrus::Host::SystemAlertProvider

    PAGE_PATH = "/admin/invariants".freeze

    def self.system_alerts
      alert = Syrus::Host::Invariants.open_violations_alert
      return [] unless alert

      [ alert.with(action_steps: [ ERB::Util.html_escape(I18n.t("syrus_dev.invariants.alert_action")) ],
                   cta: { text: I18n.t("syrus_dev.invariants.alert_cta"), path: PAGE_PATH }) ]
    end
  end
end
