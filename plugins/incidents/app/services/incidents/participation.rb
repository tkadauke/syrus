module Incidents
  class Participation
    GRANT = "incidents.participate"
    WRITE_ROLES = [ Syrus::Host::AgentRole::CHAT_PLANNER, Syrus::Host::AgentRole::CHAT_CODING,
      Syrus::Host::AgentRole::CHAT_LOCAL, Syrus::Host::AgentRole::WORKFLOW_IMPLEMENT, *ProposalAgent::COWORKERS ].freeze
    OPERATIONS = {
      "join" => :join!, "leave" => :leave!, "subscribe" => :subscribe!, "unsubscribe" => :unsubscribe!,
      "handover" => :handover!, "remove_repository" => :remove_repository!
    }.freeze

    def initialize(reference, agent: nil)
      @agent = agent
      @user = agent ? agent.user : Decisions.human!
      @actor = agent ? agent.actor : { actor_kind: "human", user_id: @user.id }
      @coworker = @actor[:coworker_id]
      delegated = Syrus::Host::Current.delegated_repository_ids
      delegated = delegated ? delegated & agent.ids : agent.ids if agent
      @scope = Policy.new(@user, delegated_repository_ids: delegated)
      @incident = @scope.find!(reference)
      @policy = DecisionPolicy.new(@incident, {})
    end

    def change!(operation, **args)
      handler = OPERATIONS.fetch(operation) { raise Decisions::Invalid }
      Incident.uncached do
        @incident.with_lock do
          @policy.lock_access!(@user)
          raise Decisions::Forbidden unless @scope.scope.exists?(id: @incident.id)

          authorize_agent_write! if @agent
          details = send(handler, **args)
          ParticipationEvent.create!(incident: @incident, operation: operation, **@actor, **details) if details
        end
      end
      { changed: true }
    rescue ArgumentError
      raise Decisions::Invalid
    end

    def preview(repository_id:)
      raise Decisions::Forbidden unless responding? && repository_id.is_a?(Integer) && @scope.repositories.exists?(id: repository_id)

      policy = DecisionPolicy::Expansion.new(@incident, { "repository_id" => repository_id })
      policy.validate!
      snapshot = policy.snapshot
      policy.audience_preview(snapshot).merge("revision" => policy.preview_revision(snapshot))
    end

    def request_expansion!(repository_id:, revision:, reason:, evidence:, idempotency_key:)
      raise Decisions::Invalid unless @agent && revision.is_a?(String) && revision.present? &&
        idempotency_key.is_a?(String) && idempotency_key.present?

      row = Decisions.propose!(action: "expand_audience", incident_id: @incident.id, proposal: { repository_id: repository_id },
        preview_revision: revision, rationale: reason, evidence: evidence, agent: self,
        idempotency_key: Digest::SHA256.hexdigest([ @actor, idempotency_key ].to_json))
      { request_id: row.id, status: row.decision&.outcome || "pending" }
    end

    UPDATES = %w[update mitigate reactivate activate].freeze
    REQUESTS = %w[resolve reopen complete merge].freeze

    def response!(operation:, proposal:, rationale:, evidence:, idempotency_key:, revision:)
      raise Decisions::Invalid unless (UPDATES + REQUESTS).include?(operation) &&
        revision.is_a?(String) && revision.present? && idempotency_key.is_a?(String) && idempotency_key.present?

      proposal = DecisionPolicy.for(operation).response_proposal(proposal, @scope)
      row = Decisions.propose!(action: operation, incident_id: @incident.id, proposal: proposal,
        response_revision: revision, rationale: rationale, evidence: evidence, agent: self,
        idempotency_key: Digest::SHA256.hexdigest([ @actor, idempotency_key ].to_json))
      { request_id: row.id, status: row.decision&.outcome || "pending" }
    end

    def response_status
      ResponseHistory.new(@incident).payload.merge(impact: SharedText.redact(@incident.impact), level: @incident.level, responding: responding?)
    end

    attr_reader :actor, :user

    # Decisions calls this with the incident locked, including on retries.
    def authorize!(policy)
      raise Decisions::Forbidden unless policy.incident == @incident

      policy.lock_access!(@user)
      authorize_agent_write! if @agent
      raise Decisions::Forbidden unless responding? && @scope.scope.exists?(id: @incident.id)
      raise Decisions::Forbidden if policy.is_a?(DecisionPolicy::Expansion) && !writable.exists?(id: policy.target_id)
    end

    def roster
      readers = @policy.audience.last
      people = Responder.where(incident: @incident, user_id: readers).select(:user_id)
      humans = Syrus::Host::UserRecord.where(id: people).order(:name, :id).pluck(:id, :name)
      coworkers = CoworkerResponder.where(incident: @incident, user_id: readers).order(:id).pluck(:coworker_id)
      { lead: lead, responding: responding?, readers: readers.size,
        subscribed: !@coworker && subscriptions.exists?,
        responders: humans.map { |id, name| { key: "user-#{id}", name: name } } +
          coworkers.map { |id| { key: "coworker-#{id}" } },
        handovers: handovers.order(id: :desc).limit(10).map { |row|
          row.slice(:id, :previous_lead, :target, :reason, :created_at, :user_id, :coworker_id, :actor_kind)
        } }
    end

    def options
      return {} unless responding? && !@incident.merged_into_id

      available = @scope.repositories.where.not(id: @policy.repository_ids)
      { can_remove: @policy.repository_ids.size > 1,
        available: available.order(:owner, :name).map { |repo| { id: repo.id, slug: repo.slug } } }
    end

    private

    def writable
      @scope.repositories.where(id: Syrus::Host::RepositoryRecord.writable_by(@user).select(:id))
    end

    # A run's repository scope and its owner's responder role confer no write authority.
    def authorize_agent_write!
      raise Decisions::Forbidden unless WRITE_ROLES.include?(@agent.role)

      raise Decisions::Forbidden unless writable.exists?(id: @incident.incident_repositories.select(:repository_id))
    end

    def lead
      return "coworker-#{@incident.lead_coworker_id}" if @incident.lead_coworker_id

      "user-#{@incident.lead_user_id}" if @incident.lead_user_id
    end

    def handovers = ParticipationEvent.where(incident: @incident, operation: "handover")
    def subscriptions = Subscription.where(incident: @incident, user_id: @user.id)
    def responding? = own_role.exists?

    def own_role
      return Responder.where(incident: @incident, user_id: @user.id) unless @coworker

      CoworkerResponder.where(incident: @incident, user_id: @user.id, coworker_id: @coworker)
    end

    def subscribe!
      raise Decisions::Forbidden if @coworker
      return if subscriptions.exists?

      subscriptions.create!
      {}
    end

    def unsubscribe!
      raise Decisions::Forbidden if @coworker

      {} if subscriptions.destroy_all.any?
    end

    def join!
      raise Decisions::Forbidden if @agent && !@coworker
      return if responding?

      own_role.create!
      {}
    end

    def leave!
      raise Decisions::Forbidden if @agent && !@coworker
      return unless responding?
      raise Decisions::Conflict if lead == (@coworker ? "coworker-#{@coworker}" : "user-#{@user.id}")

      own_role.destroy_all
      require_human!
      {}
    end

    def require_human!
      raise Decisions::Conflict unless Responder.exists?(incident: @incident, user_id: @policy.audience.last)
    end

    def handover!(target:, reason:, handover_id:)
      raise Decisions::Forbidden unless responding?
      raise Decisions::Conflict unless handovers.maximum(:id).to_i == handover_id && target != lead
      raise Decisions::Invalid unless roster[:responders].any? { |person| person[:key] == target }

      details = { previous_lead: lead, target: target, reason: explanation(reason) }
      @incident.update!(lead_user_id: target[/\Auser-(\d+)\z/, 1], lead_coworker_id: target[/\Acoworker-(\d+)\z/, 1])
      details
    end

    def remove_repository!(repository_id:, reason:)
      raise Decisions::Forbidden unless responding? && repository_id.is_a?(Integer) &&
        @scope.repositories_for(@incident).exists?(id: repository_id)
      raise Decisions::Forbidden if @agent && !writable.exists?(id: repository_id)
      raise Decisions::Conflict if @policy.repository_ids.one?

      link = @incident.incident_repositories.find_by!(repository_id: repository_id)
      raise Decisions::Conflict unless link.destroy
      @incident.touch
      { target: repository_id.to_s, reason: explanation(reason) }
    end

    def explanation(reason)
      raise Decisions::Invalid unless reason.is_a?(String) && reason.present? && reason.bytesize <= 4000

      reason
    end
  end
end
