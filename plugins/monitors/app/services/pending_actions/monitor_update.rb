module PendingActions
  class MonitorUpdate < Syrus::Host::PendingActionBase
    include Monitors::PendingChange

    action_key "monitor_update"

    def self.operation_class = Monitors::Operations::Update

    def execution_label = "Update monitor..."
  end
end
