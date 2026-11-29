module PendingActions
  class RollbackCoworkerEnvironment < CoworkerEnvironmentAction
    action_key "rollback_coworker_environment"
    def perform
      require_feature!
      lifecycle.rollback!(actor:, target_revision: revision)
    end
  end
end
