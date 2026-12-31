module Coworkers
  class RunContextContributor
    include Syrus::Host::McpRunContextContributor

    def self.context_attributes(run:, role:)
      target = run.step.details.to_h["reviewer_target"]
      if target.present?
        coworker = Syrus::Host::ReviewerTargets.resolve(target, owner: run.job.owner_user || run.job.user, repository: run.job.repository).fetch(:record)
        return reviewer_context(coworker, run)
      end
      return {} unless role == Syrus::Host::AgentRoles::COWORKER && run.job.origin == "coworkers"

      coworker = Coworkers::Coworker.find_by(id: run.job.origin_id)
      return {} unless coworker

      # One-off runs must retain the chat they were launched from: that chat
      # owns the authorized repository attachments and remains the explicit
      # operator-observation destination. Runtime execution ownership itself
      # is Job-scoped. Scheduled runs intentionally fall
      # back to the coworker's main chat through BackgroundRunDestination.
      destination_chat = Coworkers::BackgroundRunDestination.for_workflow!(run.workflow)
      permission_entries = coworker.permission_rules.entries
      allowed_capabilities = Coworkers::GrantCatalog.allowed_capabilities(permission_entries)
      {
        chat_session: destination_chat,
        allowed_memory_scopes: %w[ global repository instance ],
        allowed_chat_session_ids: coworker.readable_chat_session_ids,
        granted_capabilities: allowed_capabilities,
        capability_scopes: capability_scopes(permission_entries, allowed_capabilities),
        agent_actor: coworker
      }
    end

    def self.reviewer_context(coworker, run)
      reviewer_attributes(coworker, run.job)
    end

    # One effective review scope, used for the reviewer's tools and for what
    # its prompt may quote: read-only code access, plus read access to
    # incident history in the reviewed repository only when the coworker holds
    # `incidents.participate` there. Mutations stay unavailable because the
    # incident tools refuse non-participant roles and the proposal grant is
    # never added.
    def self.reviewer_attributes(coworker, job)
      scope = authorize_reviewer!(coworker, owner_id: job.effective_owner_id, repository_id: job.repository_id)
      allowed = Coworkers::GrantCatalog.allowed_capabilities(coworker.permission_rules.entries)
      granted = [ "code.read" ]
      scopes = { "code.read" => [ job.repository_id ] }
      incident_scope = scope["incidents.participate"]
      if allowed.include?("incidents.participate") &&
          (incident_scope == "all" || Array(incident_scope).map(&:to_i).include?(job.repository_id))
        granted << "incidents.participate"
        scopes["incidents.participate"] = [ job.repository_id ]
      end
      { granted_capabilities: granted, capability_scopes: scopes, agent_actor: coworker }
    end

    def self.review_prompt_grants(coworker, job)
      attributes = reviewer_attributes(coworker, job)
      { agent_actor: coworker, capability_scopes: attributes[:capability_scopes].slice("incidents.participate") }
    rescue Syrus::Host::ReviewerTargets::TargetUnavailable, ArgumentError
      {}
    end

    def self.authorize_reviewer!(coworker, owner_id:, repository_id:)
      raise Syrus::Host::ReviewerTargets::TargetUnavailable, "coworker reviewer is not active" unless coworker.state == "active"
      raise ArgumentError, "coworker reviewer owner does not match the Job owner" unless coworker.owner_user_id == owner_id
      permission_entries = coworker.permission_rules.entries
      scope = capability_scopes(permission_entries, Coworkers::GrantCatalog.allowed_capabilities(permission_entries))
      raise ArgumentError, "coworker reviewer is not authorized for this repository" unless Array(scope["code.read"]).map(&:to_i).include?(repository_id)

      scope
    end
    private_class_method :authorize_reviewer!

    def self.capability_scopes(entries, allowed)
      entries.filter_map do |entry|
        [ entry[:capability], entry[:scope] ] if allowed.include?(entry[:capability])
      end.to_h
    end
    private_class_method :capability_scopes
  end
end
