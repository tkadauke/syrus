module DataInvariants
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = Syrus::Host::AgentRole::CHAT_ROLES

    VIEW_OPERATIONS = {
      "list_data_invariant_rules" => "rules",
      "read_data_invariant_rule" => "rules",
      "list_data_invariant_checks" => "checks",
      "read_data_invariant_check" => "checks",
      "list_data_invariant_violations" => "violations",
      "read_data_invariant_violation" => "violations",
      "list_data_invariant_job_links" => "job_links"
    }.freeze

    register_resource_scope :data_invariant
    def self.view_scope(arguments)
      arguments.to_h.stringify_keys.slice("rule_id", "rule_version_id", "check_id", "violation_id")
        .select { |_, value| Integer === value && value.positive? }
    end

    views = VIEW_OPERATIONS.transform_values do |resource|
      { effects: %i[confidential_read], deniable_reason: :instance_wide_observability,
        capability: "data_invariants.view_#{resource}@v1", resource_scope: :data_invariant,
        reuse_completed_result: false, resource_scope_resolver: method(:view_scope) }
    end
    views.merge(
      "observe" => { effects: %i[confidential_read], deniable_reason: :instance_wide_observability },
      "manage" => { effects: %i[internal_write persistent_autonomy] }
    ).each do |name, policy|
      effects = policy.fetch(:effects)
      capability = policy.fetch(:capability, "data_invariants.#{name}@v1")
      operation = "data_invariants/#{name}@v1"
      register_capability(
        capability: capability, operation: operation,
        presentation: Syrus::Host::CapabilityPresentation.for(capability: capability, operation: operation),
        **policy.except(:capability, :resource_scope), risk: :medium,
        requestable_roles: ROLES, defaults: ROLES.index_with { :ask },
        maximum_autonomy: :invocation, authority_durations: %i[invocation],
        resource_scope: policy.fetch(:resource_scope, { type: :none }),
        breadth_ceilings: %i[family tool resource].index_with { :invocation },
        classifier: ->(_arguments) { { operation: operation, effects: effects, risk: :medium, confidence: :certain } },
        fingerprint_normalizer: ->(arguments) { arguments.to_h.deep_stringify_keys },
        redactor: ->(_arguments) { {} }
      )
    end
  end
end
