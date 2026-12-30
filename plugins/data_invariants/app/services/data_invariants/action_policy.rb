module DataInvariants
  # The operator's authority is independent of the agent's invocation approval.
  # View grants never convey SQL access or control over a check.
  class ActionPolicy
    # Scheduled checks use the publisher's original surface. Never fall back
    # to administrator credentials when a publishing chat is gone.
    def self.execution_context(target, user_id:, chat_id:, app: false)
      if chat_id
        chat = Syrus::Host::ChatSessionRecord.find_by(id: chat_id, user_id: user_id)
        return unless chat

        context = Syrus::Host::ToolContext.from_server_context(chat_session: chat)
      else
        user = Syrus::Host::Users.where(id: user_id).first
        return unless user && (app || user.admin?)

        context = Syrus::Host::ToolContext.new(surface: app ? :api : :admin, role: nil, user: user)
      end
      context if new(context).allowed?(:run, target: target)
    end

    def initialize(context)
      @context = context
    end

    def discoverable_actions
      return [] unless eligible?
      actions = @context.chat? ? ActionGrant::ACTIONS.excluding("connections", "acknowledge", "manage_job_policy") : ActionGrant::ACTIONS
      return actions if @context.user.admin?

      ActionGrant.where(user_id: @context.user.id, action: actions).distinct.pluck(:action)
    end

    def allowed?(action, target: nil)
      return false unless ActionGrant::ACTIONS.include?(action.to_s) && eligible?
      return true if @context.user.admin?

      grants = ActionGrant.where(user_id: @context.user.id, action: action.to_s)
      target ? grants.exists?(target_id: target.id) : grants.exists?
    end

    def authorize_activation!(target, operation)
      actions = %i[activate test]
      actions << :cursor unless operation == "resume"
      authorize!(target, *actions)
    end

    def authorize_schedule!(target)
      authorize_target!(target, :edit, :activate)
      return unless target.read_credential_id

      target.database(context: @context).authorize_execution!(@context)
    rescue Database::Rejected
      raise ActiveRecord::RecordNotFound
    end

    def authorize_target!(target, *actions)
      raise ActiveRecord::RecordNotFound unless actions.any? && actions.all? { |action| allowed?(action, target: target) }
    end

    def authorize!(target, *actions)
      authorize_target!(target, *actions)
      authorize_credential!(target)
    end

    def authorize_credential!(target)
      return unless target.read_credential_id

      credential = CredentialStore::Broker.resolve_credential!(context: @context, credential_ref: target.read_credential_id)
      raise ActiveRecord::RecordNotFound unless CredentialStore::Broker.surface_allowed?(credential, surface: @context.surface)

      credential
    rescue CredentialStore::Broker::Error
      raise ActiveRecord::RecordNotFound
    end

    private

    def eligible?
      return false unless DataInvariants.enabled? && @context.user&.persisted? && !@context.agent_actor

      %i[admin api].include?(@context.surface) || (@context.chat? && PermissionProvider::ACTION_ROLES.include?(@context.role))
    end
  end
end
