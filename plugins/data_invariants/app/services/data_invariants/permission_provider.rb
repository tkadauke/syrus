module DataInvariants
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = Syrus::Host::AgentRole::CHAT_ROLES

    ACTION_ROLES = (ROLES - [ Syrus::Host::AgentRole::CHAT_EVALUATOR ]).freeze
    ACTION_OPERATIONS = {
      "list_data_invariant_connections" => [ :connections, %i[confidential_read] ],
      "bind_data_invariant_connection" => [ :connections, %i[operational internal_write] ],
      "file_data_invariant_job" => [ :file_job, %i[operational internal_write persistent_autonomy] ],
      "create_data_invariant_rule" => [ :edit, %i[credential_use internal_write] ],
      "update_data_invariant_rule" => [ :edit, %i[credential_use internal_write] ],
      "enable_data_invariant_rule" => [ :activate, %i[credential_use internal_write persistent_autonomy] ],
      "disable_data_invariant_rule" => [ :activate, %i[internal_write operational] ],
      "test_data_invariant_rule" => [ :test, %i[credential_use confidential_read network_read] ],
      "run_data_invariant_rule" => [ :run, %i[credential_use operational internal_write] ],
      "reset_data_invariant_cursor" => [ :cursor, %i[operational internal_write] ]
    }.freeze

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

    def self.action_scope(arguments)
      arguments.to_h.stringify_keys.slice("connection_id", "replica_connection_id", "target_id", "rule_id", "violation_id", "version_id", "from_check_id", "expected_number")
        .select { |_, value| Integer === value && value.positive? }
    end

    def self.action_evidence(arguments)
      args = arguments.to_h.stringify_keys
      evidence = action_scope(args)
      evidence["confirm_reset"] = true if args["confirm_reset"] == true
      evidence["confirm"] = true if args["violation_id"] && args["confirm"] == true
      operation = args["operation"]
      evidence["operation"] = operation if %w[resume rewind full_reset].include?(operation)
      decision = args["confirm_same_identity"]
      evidence["confirm_same_identity"] = decision if [ true, false ].include?(decision)
      evidence
    end

    views = VIEW_OPERATIONS.transform_values do |resource|
      { effects: %i[confidential_read], deniable_reason: :instance_wide_observability,
        capability: "data_invariants.view_#{resource}@v1", resource_scope: :data_invariant,
        reuse_completed_result: false, resource_scope_resolver: method(:view_scope) }
    end
    actions = ACTION_OPERATIONS.transform_values do |action, effects|
      { capability: "data_invariants.#{action}_rules@v1", effects: effects, resource_scope: :data_invariant,
        reuse_completed_result: false, resource_scope_resolver: method(:action_scope) }
    end

    actions.fetch("list_data_invariant_connections").merge!(capability: "data_invariants.list_connections@v1",
      deniable_reason: :instance_wide_observability)
    actions.fetch("bind_data_invariant_connection")[:capability] = "data_invariants.bind_connection@v1"
    actions.fetch("file_data_invariant_job")[:capability] = "data_invariants.file_job@v1"

    views.merge(actions).merge(
      "observe" => { effects: %i[confidential_read], deniable_reason: :instance_wide_observability },
      "manage" => { effects: %i[internal_write persistent_autonomy] }
    ).each do |name, policy|
      roles = actions.key?(name) ? ACTION_ROLES : ROLES
      effects = policy.fetch(:effects)
      capability = policy.fetch(:capability, "data_invariants.#{name}@v1")
      operation = "data_invariants/#{name}@v1"
      register_capability(
        capability: capability, operation: operation,
        presentation: Syrus::Host::CapabilityPresentation.for(capability: capability, operation: operation),
        **policy.except(:capability, :resource_scope), risk: :medium,
        requestable_roles: roles, defaults: roles.index_with { :ask },
        maximum_autonomy: :invocation, authority_durations: %i[invocation],
        resource_scope: policy.fetch(:resource_scope, { type: :none }),
        breadth_ceilings: %i[family tool resource].index_with { :invocation },
        classifier: ->(_arguments) { { operation: operation, effects: effects, risk: :medium, confidence: :certain } },
        fingerprint_normalizer: ->(arguments) { arguments.to_h.deep_stringify_keys },
        redactor: actions.key?(name) ? method(:action_evidence) : ->(_arguments) { {} }
      )
    end
  end
end
