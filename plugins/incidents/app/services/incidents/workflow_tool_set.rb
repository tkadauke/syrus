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

      definitions = super(tier: :deferred).reject { |tool| %w[preview_incident_chat propose_incident_follow_up].include?(tool[:name]) }
      return definitions unless context && !Participation::WRITE_ROLES.include?(context.role)

      definitions.filter_map do |definition|
        next if GRAPH_WRITES.include?(definition[:name])
        next if RESPONSE.key?(definition[:name]) || %w[draft_incident_review request_incident_review_sign_off set_incident_disposition link_incident_resource unlink_incident_resource publish_incident_graph write_incident_timeline attach_incident_media connect_incident_chat].include?(definition[:name])
        next definition unless definition[:name] == PARTICIPANTS

        definition.deep_merge(description: "Use status to inspect responders and recent handovers.",
          input_schema: { properties: { operation: { enum: [ "status" ] } } })
      end
    end
  end
end
