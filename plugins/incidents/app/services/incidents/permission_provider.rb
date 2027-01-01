module Incidents
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = (Syrus::Host::AgentRole::CHAT_ROLES + Syrus::Host::AgentRole::WORKFLOW_ROLES + ProposalAgent::COWORKERS).uniq.freeze
    CAPABILITY = "incidents.records@v1"

    READS = %w[search_incidents list_incidents read_incident find_related_incidents read_incident_review list_outstanding_incident_work list_incident_links preview_incident_chat list_incident_media read_incident_media read_incident_graphs read_incident_timeline incident_proposal_status].freeze
    TOOLS = %w[search_incidents list_incidents read_incident find_related_incidents read_incident_review draft_incident_review request_incident_review_sign_off list_outstanding_incident_work propose_incident_follow_up set_incident_disposition list_incident_links link_incident_resource unlink_incident_resource list_incident_media read_incident_media read_incident_graphs read_incident_timeline connect_incident_chat preview_incident_chat attach_incident_media publish_incident_graph write_incident_timeline update_incident request_incident_decision manage_incident_participants propose_incident revise_incident_proposal withdraw_incident_proposal incident_proposal_status].freeze

    (READS | TOOLS).each do |name|
      read = READS.include?(name)
      effects = read ? %i[confidential_read] : %i[internal_write]
      risk = read ? :low : :medium
      operation = "incidents.records/#{name}@v1"
      register_capability(
        capability: CAPABILITY, operation: operation,
        presentation: Syrus::Host::CapabilityPresentation.for(capability: CAPABILITY, operation: operation),
        effects: effects, risk: risk, requestable_roles: ROLES, essential: read,
        deniable_reason: read ? nil : :shared_state,
        defaults: ROLES.index_with { |role| ProposalAgent::COWORKERS.include?(role) ? :ask : :allow }, maximum_autonomy: :permanent,
        authority_durations: Syrus::Host::CapabilityDescriptor::AUTHORITY_DURATIONS,
        resource_scope: { type: :none },
        classifier: ->(_) { { operation: operation, effects: effects, risk: risk, confidence: :certain } },
        fingerprint_normalizer: ->(args) { args.to_h.stringify_keys.sort.to_h },
        redactor: ->(_) { {} }
      )
    end
  end
end
