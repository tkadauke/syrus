module Incidents
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = (Syrus::Host::AgentRole::CHAT_ROLES + Syrus::Host::AgentRole::WORKFLOW_ROLES).uniq.freeze
    CAPABILITY = "incidents.records@v1"

    %w[list_incidents read_incident].each do |name|
      operation = "incidents.records/#{name}@v1"
      register_capability(
        capability: CAPABILITY, operation: operation,
        presentation: Syrus::Host::CapabilityPresentation.for(capability: CAPABILITY, operation: operation),
        effects: %i[confidential_read], risk: :low, requestable_roles: ROLES, essential: true,
        defaults: ROLES.index_with { :allow }, maximum_autonomy: :permanent,
        authority_durations: Syrus::Host::CapabilityDescriptor::AUTHORITY_DURATIONS,
        resource_scope: { type: :none },
        classifier: ->(_) { { operation: operation, effects: %i[confidential_read], risk: :low, confidence: :certain } },
        fingerprint_normalizer: ->(args) { args.to_h.stringify_keys.sort.to_h },
        redactor: ->(_) { {} }
      )
    end
  end
end
