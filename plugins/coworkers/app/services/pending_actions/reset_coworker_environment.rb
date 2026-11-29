module PendingActions
  class ResetCoworkerEnvironment < CoworkerEnvironmentAction
    action_key "reset_coworker_environment"
    def perform = lifecycle.reset!(reason:, actor:)
    private
    def revision_required? = false
  end
end
