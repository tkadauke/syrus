module PendingActions
  class DenyCoworkerEnvironmentPublication < CoworkerEnvironmentAction
    action_key "deny_coworker_environment_publication"
    def perform
      require_feature!
      raise Coworkers::EnvironmentRevision::InvalidTransition, "only a candidate can be denied" unless revision.candidate?
      lifecycle.reject!(revision, code: "administrator_denied_publication", actor:)
    end
  end
end
