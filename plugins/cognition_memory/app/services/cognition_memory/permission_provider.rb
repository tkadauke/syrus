module CognitionMemory
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    OPERATION = "cognition.memory/write@v1".freeze
    ROLES = Syrus::Host::AgentRole::CHAT_ROLES.freeze

    register_capability(
      capability: "cognition.memory@v1", operation: OPERATION,
      presentation: Syrus::Host::CapabilityPresentation.for(capability: "cognition.memory@v1", operation: OPERATION),
      effects: %i[external_write credential_use], risk: :medium,
      requestable_roles: ROLES, defaults: ROLES.index_with { :ask }, maximum_autonomy: :invocation,
      authority_durations: %i[invocation], resource_scope: { type: :none },
      breadth_ceilings: %i[family tool resource].index_with { :invocation },
      classifier: ->(_arguments) { { operation: OPERATION, effects: %i[external_write credential_use], risk: :medium, confidence: :certain } },
      fingerprint_normalizer: ->(arguments) { arguments.to_h.stringify_keys.slice("content", "project_key") },
      redactor: ->(arguments) { arguments.to_h.stringify_keys.transform_values { |value| value.to_s.length > 120 ? "[REDACTED MEMORY CONTENT]" : value } }
    )
  end
end
