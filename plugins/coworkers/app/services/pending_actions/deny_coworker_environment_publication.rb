module PendingActions
  class DenyCoworkerEnvironmentPublication < CoworkerEnvironmentAction
    action_key "deny_coworker_environment_publication"
    def perform
      require_feature!
      candidate = revision
      raise Coworkers::EnvironmentRevision::InvalidTransition, "only a candidate can be denied" unless candidate.candidate?
      lifecycle.reject!(candidate, code: "administrator_denied_publication", actor:)
      candidate
    end
  end
end
