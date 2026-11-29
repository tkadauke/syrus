module PendingActions
  class ReverifyCoworkerEnvironment < CoworkerEnvironmentAction
    action_key "reverify_coworker_environment"
    def perform
      require_feature!
      record = revision
      Syrus::Host::RuntimeImages.reverify(image: record.runtime_image, build_request: record.build_request)
    end
  end
end
