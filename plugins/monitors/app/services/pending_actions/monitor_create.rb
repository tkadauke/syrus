module PendingActions
  class MonitorCreate < Syrus::Host::PendingActionBase
    include Monitors::PendingChange

    action_key "monitor_create"

    def self.operation_class = Monitors::Operations::Create

    def execution_label = "Create monitor..."
  end
end
