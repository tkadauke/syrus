module Incidents
  class WorkflowToolSet < ChatToolSet
    include Syrus::Host::McpToolSet

    def self.available_for?(repository) = Incidents.enabled? && repository.present?

    def self.available_for_context?(context)
      context.run? && (Syrus::Host::AgentRole::WORKFLOW_ROLES + ProposalAgent::COWORKERS).include?(context.role) &&
        available_for?(context.repository)
    end

    def self.tool_definitions(context: nil)
      return [] if context && !available_for_context?(context)

      super(tier: :deferred)
    end
  end
end
