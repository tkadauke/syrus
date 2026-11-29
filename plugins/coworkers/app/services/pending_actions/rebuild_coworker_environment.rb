module PendingActions
  class RebuildCoworkerEnvironment < CoworkerEnvironmentAction
    action_key "rebuild_coworker_environment"
    def perform
      require_feature!
      source = revision
      replacement = environment.revisions.create!(number: environment.next_revision_number, state: "draft",
        source_digest: source.source_digest, source_manifest: source.source_manifest, created_by_user: user)
      Coworkers::EnvironmentBuildRequest.new(environment.coworker, nil).call_revision(replacement, created_by: user, reason:)
    end
  end
end
