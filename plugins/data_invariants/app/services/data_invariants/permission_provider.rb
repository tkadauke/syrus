module DataInvariants
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = Syrus::Host::AgentRole::CHAT_ROLES

    { "observe" => %i[confidential_read], "manage" => %i[internal_write persistent_autonomy] }.each do |name, effects|
      capability = "data_invariants.#{name}@v1"
      operation = "data_invariants/#{name}@v1"
      register_capability(
        capability: capability, operation: operation,
        presentation: Syrus::Host::CapabilityPresentation.for(capability: capability, operation: operation),
        effects: effects, risk: :medium, requestable_roles: ROLES, defaults: ROLES.index_with { :ask },
        maximum_autonomy: :invocation, authority_durations: %i[invocation], resource_scope: { type: :none },
        classifier: ->(_arguments) { { operation: operation, effects: effects, risk: :medium, confidence: :certain } },
        fingerprint_normalizer: ->(arguments) { arguments.to_h.deep_stringify_keys },
        redactor: ->(_arguments) { {} }
      )
    end
  end
end
