module PendingActions
  class MonitorRunNow < Syrus::Host::PendingActionBase
    include Monitors::PendingChange

    action_key "monitor_run_now"

    def self.operation_class = Monitors::Operations::RunNow

    def execution_label = "Run monitor..."
  end
end
