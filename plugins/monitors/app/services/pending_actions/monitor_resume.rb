module PendingActions
  class MonitorResume < Syrus::Host::PendingActionBase
    include Monitors::PendingChange

    action_key "monitor_resume"

    def self.operation_class = Monitors::Operations::Resume

    def execution_label = "Resume monitor..."
  end
end
