module PendingActions
  class RevokeCoworkerEnvironment < CoworkerEnvironmentAction
    action_key "revoke_coworker_environment"
    def perform = lifecycle.revoke!(revision, reason:, actor:, severity: payload["severity"])
  end
end
