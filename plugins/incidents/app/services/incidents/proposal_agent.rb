module Incidents
  # Identity and scope come exclusively from the host's invocation context.
  class ProposalAgent
    GRANT = "incidents.propose"
    COWORKERS = [ Syrus::Host::AgentRole::COWORKER_CHAT, Syrus::Host::AgentRole::COWORKER ].freeze
    attr_reader :user, :actor, :ids, :role

    def initialize(context, grant_name: GRANT)
      raise Decisions::Forbidden unless Incidents.enabled? && context.user && (context.chat? || context.run?)

      @role = context.role
      @user = context.user
      @ids = context.allowed_repository_ids
      if COWORKERS.include?(context.role) || context.agent_actor
        grant = context.capability_scopes[grant_name]
        raise Decisions::Forbidden unless grant && context.agent_actor&.id.present?

        scoped = grant == "all" ? Policy.new(user).repositories.pluck(:id) : Array(grant).map(&:to_i)
        @ids = context.chat? && ids.empty? ? scoped : ids & scoped
      end
      @ids &= [ context.run.job.repository_id ] if context.run?
      @actor = { user_id: user.id, actor_kind: "agent", run_id: context.run&.id,
        chat_session_id: context.chat? ? context.chat_session.id : nil, coworker_id: context.agent_actor&.id }
    end

    def authorize!(policy)
      raise Decisions::Forbidden unless policy.is_a?(DecisionPolicy::Filing) &&
        (policy.repository_ids - ids).empty? && policy.visible?(user)
    end

    def find!(id)
      row = DecisionRequest.lock.find_by!(id: id, action: "file")
      raise Decisions::Forbidden unless row.requester.slice(*actor.keys) == actor.stringify_keys

      authorize!(row.policy)
      row
    end

    def withdraw!(row)
      if row.decision
        raise Decisions::Conflict unless row.decision.outcome == "withdrawn" && row.decision.actor_kind == "agent"
      else
        DecisionEvent.create!(**actor, decision_request: row, terminal: true, outcome: "withdrawn")
      end
      row.reload
    end
  end
end
