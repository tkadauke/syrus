module PendingActions
  class CoworkerEnvironmentAction < Syrus::Host::PendingActionBase
    # Each action lives in its own file, named after its key, so the pending
    # action registry and Zeitwerk load it on demand; a second class in this
    # file would be re-opened against a stale superclass on code reload.
    ACTION_KEYS = %w[
      approve_coworker_environment_publication
      deny_coworker_environment_publication
      rollback_coworker_environment
      revoke_coworker_environment
      reset_coworker_environment
      rebuild_coworker_environment
      reverify_coworker_environment
      terminate_coworker_environment_executions
      reconcile_coworker_environment
    ].freeze
    REASON_MAX_LENGTH = 500

    admin_only!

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
end
