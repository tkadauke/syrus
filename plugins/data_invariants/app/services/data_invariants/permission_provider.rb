module DataInvariants
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = Syrus::Host::AgentRole::CHAT_ROLES

    {
      "observe" => { effects: %i[confidential_read], deniable_reason: :instance_wide_observability },
      "manage" => { effects: %i[internal_write persistent_autonomy] }
    }.each do |name, policy|
      effects = policy.fetch(:effects)
      capability = "data_invariants.#{name}@v1"
      operation = "data_invariants/#{name}@v1"
      register_capability(
        capability: capability, operation: operation,
        presentation: Syrus::Host::CapabilityPresentation.for(capability: capability, operation: operation),
        **policy, risk: :medium, requestable_roles: ROLES, defaults: ROLES.index_with { :ask },
        maximum_autonomy: :invocation, authority_durations: %i[invocation], resource_scope: { type: :none },
        breadth_ceilings: %i[family tool resource].index_with { :invocation },
        classifier: ->(_arguments) { { operation: operation, effects: effects, risk: :medium, confidence: :certain } },
        fingerprint_normalizer: ->(arguments) { arguments.to_h.deep_stringify_keys },
        redactor: ->(_arguments) { {} }
      )
    end
  end
end
