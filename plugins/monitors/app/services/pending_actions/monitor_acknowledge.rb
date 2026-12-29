module PendingActions
  class MonitorAcknowledge < Syrus::Host::PendingActionBase
    include Monitors::PendingChange

    action_key "monitor_acknowledge"

    def self.operation_class = Monitors::Operations::Acknowledge

    def execution_label = I18n.t("monitors.confirm.acknowledging")
  end
end
