module PendingActions
  class ApproveCoworkerEnvironmentPublication < CoworkerEnvironmentAction
    action_key "approve_coworker_environment_publication"
    def perform
      require_feature!
      risk = Coworkers::EnvironmentTools::RequestPublication.publication_risk(environment, revision)
      authority = Coworkers::EnvironmentPublicationAuthority.administrator_approval(
        user:, owner: environment.coworker.owner_user, coworker: environment.coworker,
        environment:, revision:, risk:, reason:
      )
      lifecycle.publish!(revision, actor:, authority:)
    end
  end
end
