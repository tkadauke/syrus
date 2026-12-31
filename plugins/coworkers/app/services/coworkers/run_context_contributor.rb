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
      authorize_reviewer!(coworker, owner_id: run.job.effective_owner_id, repository_id: run.job.repository_id)
      { granted_capabilities: [ "code.read" ], capability_scopes: { "code.read" => [ run.job.repository_id ] }, agent_actor: coworker }
    end

    # What a review prompt may quote for a reviewing coworker. It passes the same
    # checks as the reviewer's tool context and adds only the coworker's
    # incident scope, so evidence is embedded inline while the reviewer's tools
    # stay read-only code access.
    def self.review_prompt_grants(coworker, job)
      authorize_reviewer!(coworker, owner_id: job.effective_owner_id, repository_id: job.repository_id)
      entries = coworker.permission_rules.entries
      scopes = capability_scopes(entries, Coworkers::GrantCatalog.allowed_capabilities(entries))
      { agent_actor: coworker, capability_scopes: scopes.slice("incidents.participate") }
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
