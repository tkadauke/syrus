module PendingActions
  class CoworkerEnvironmentAction < Syrus::Host::PendingActionBase
    ACTION_KEYS = []
    REASON_MAX_LENGTH = 500

    admin_only!

    def self.environment_action_key(key)
      ACTION_KEYS << key.to_s
      action_key(key)
    end

    def self.supports_action?(key) = ACTION_KEYS.include?(key.to_s)

    def validate_payload(errors)
      errors.add(:payload, "environment_id is required") if payload["environment_id"].blank?
      errors.add(:payload, "revision_id is required") if revision_required? && payload["revision_id"].blank?
      errors.add(:reason, "is too long (maximum is #{REASON_MAX_LENGTH} characters)") if reason.length > REASON_MAX_LENGTH
    end

    def action_detail = "coworker environment: #{payload['environment_id']}, revision: #{payload['revision_id'] || 'current'}"
    def execute
      super
    rescue Coworkers::EnvironmentRevision::InvalidTransition, Coworkers::EnvironmentBuildRequest::Disabled => error
      raise ArgumentError, error.message
    end

    private

    def environment
      @environment ||= Coworkers::Environment.find(payload.fetch("environment_id"))
    end

    def revision
      record = environment.revisions.find(payload.fetch("revision_id"))
      record.reload
    end

    def lifecycle = Coworkers::EnvironmentLifecycle.new(environment)
    def actor = "administrator:#{user.id}"
    def revision_required? = true
    def require_feature!
      return if Feature.coworker_custom_environments_enabled?

      raise Coworkers::EnvironmentBuildRequest::Disabled, "coworker custom environments are not enabled"
    end
  end

  class ApproveCoworkerEnvironmentPublication < CoworkerEnvironmentAction
    environment_action_key "approve_coworker_environment_publication"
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

  class DenyCoworkerEnvironmentPublication < CoworkerEnvironmentAction
    environment_action_key "deny_coworker_environment_publication"
    def perform
      require_feature!
      raise Coworkers::EnvironmentRevision::InvalidTransition, "only a candidate can be denied" unless revision.candidate?
      lifecycle.reject!(revision, code: "administrator_denied_publication", actor:)
    end
  end

  class RollbackCoworkerEnvironment < CoworkerEnvironmentAction
    environment_action_key "rollback_coworker_environment"
    def perform
      require_feature!
      lifecycle.rollback!(actor:, target_revision: revision)
    end
  end

  class RevokeCoworkerEnvironment < CoworkerEnvironmentAction
    environment_action_key "revoke_coworker_environment"
    def perform = lifecycle.revoke!(revision, reason:, actor:, severity: payload["severity"])
  end

  class ResetCoworkerEnvironment < CoworkerEnvironmentAction
    environment_action_key "reset_coworker_environment"
    def perform = lifecycle.reset!(reason:, actor:)
    private
    def revision_required? = false
  end

  class RebuildCoworkerEnvironment < CoworkerEnvironmentAction
    environment_action_key "rebuild_coworker_environment"
    def perform
      require_feature!
      source = revision
      replacement = environment.revisions.create!(number: environment.next_revision_number, state: "draft",
        source_digest: source.source_digest, source_manifest: source.source_manifest, created_by_user: user)
      Coworkers::EnvironmentBuildRequest.new(environment.coworker, nil).call_revision(replacement, created_by: user, reason:)
    end
  end

  class ReverifyCoworkerEnvironment < CoworkerEnvironmentAction
    environment_action_key "reverify_coworker_environment"
    def perform
      require_feature!
      record = revision
      Syrus::Host::RuntimeImages.reverify(image: record.runtime_image, build_request: record.build_request)
    end
  end

  class TerminateCoworkerEnvironmentExecutions < CoworkerEnvironmentAction
    environment_action_key "terminate_coworker_environment_executions"
    def perform = lifecycle.terminate_executions!(revision, reason:, actor:)
  end

  class ReconcileCoworkerEnvironment < CoworkerEnvironmentAction
    environment_action_key "reconcile_coworker_environment"
    def perform
      Coworkers::EnvironmentReconciler.new.call(environment:)
      environment.reload
    end
    private
    def revision_required? = false
  end

  CoworkerEnvironmentAction::ACTION_KEYS.freeze
end
