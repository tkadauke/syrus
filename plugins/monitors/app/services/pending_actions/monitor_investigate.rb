module PendingActions
  class MonitorInvestigate < Syrus::Host::PendingActionBase
    include Monitors::PendingChange

    action_key "monitor_investigate"

    def self.operation_class = Monitors::Operations::Investigate

    def execution_label = "Start investigation..."
  end
end
