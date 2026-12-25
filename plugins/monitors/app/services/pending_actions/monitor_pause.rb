module PendingActions
  class MonitorPause < Syrus::Host::PendingActionBase
    include Monitors::PendingChange

    action_key "monitor_pause"

    def self.operation_class = Monitors::Operations::Pause

    def execution_label = "Pause monitor..."
  end
end
