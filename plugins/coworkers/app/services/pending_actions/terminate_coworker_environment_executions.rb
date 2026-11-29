module PendingActions
  class TerminateCoworkerEnvironmentExecutions < CoworkerEnvironmentAction
    action_key "terminate_coworker_environment_executions"
    def perform = lifecycle.terminate_executions!(revision, reason:, actor:)
  end
end
