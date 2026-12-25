module Monitors
  # Permission contract for the monitor tools. Monitors are instance
  # configuration that keeps running checks (and may start work) after the chat
  # is gone, so everything that changes one asks by default. The tools that
  # change a monitor create their own confirmation card, which stands in for
  # the generic ask; a dry run starts a real run against the target and asks as
  # well.
  class PermissionProvider
    include Syrus::Host::PermissionProvider

    ROLES = Syrus::Host::AgentRole::CHAT_ROLES
    # An investigation agent reads the monitor behind its Job and reports.
    INVESTIGATION_ROLES = [ Syrus::Host::AgentRole::WORKFLOW_IMPLEMENT ].freeze
    OBSERVE = "monitors.observe@v1".freeze
    MANAGE = "monitors.manage@v1".freeze
    REPORT = "monitors.report@v1".freeze

    INVOCATION = %i[invocation].freeze

    class << self
      # Exact arguments, key-sorted, with omitted optionals dropped so an
      # omitted argument and an explicit nil fingerprint identically.
      def normalize_arguments(arguments)
        arguments.to_h.transform_keys(&:to_s).reject { |_key, value| value.nil? }.sort_by { |key, _| key }.to_h
      end

      # A definition can carry long script sources; the audit trail keeps its
      # shape, not its text.
      def redact_arguments(arguments)
        normalize_arguments(arguments).transform_values { |value| value.is_a?(Hash) || value.is_a?(Array) ? "[REDACTED DEFINITION]" : value }
      end

      def define(capability:, name:, effects:, risk:, default:, maximum_autonomy:, durations:, essential: false, roles: ROLES)
        operation = "monitors/#{name}@v1"
        register_capability(
          capability: capability, operation: operation, effects: effects, risk: risk, essential: essential,
          presentation: Syrus::Host::CapabilityPresentation.for(capability: capability, operation: operation),
          requestable_roles: roles, defaults: roles.index_with { default },
          maximum_autonomy: maximum_autonomy, authority_durations: durations,
          resource_scope: { type: :none },
          classifier: ->(_arguments) { { operation: operation, effects: effects, risk: risk, confidence: :certain } },
          fingerprint_normalizer: method(:normalize_arguments), redactor: method(:redact_arguments)
        )
      end
    end

    READ = Syrus::Host::CapabilityDescriptor::AUTHORITY_DURATIONS

    %w[list targets].each do |name|
      define(capability: OBSERVE, name: name, effects: %i[confidential_read], risk: :low, essential: true,
             default: :allow, maximum_autonomy: :permanent, durations: READ)
    end
    %w[show runs].each do |name|
      define(capability: OBSERVE, name: name, effects: %i[confidential_read], risk: :low, essential: true,
             default: :allow, maximum_autonomy: :permanent, durations: READ, roles: ROLES + INVESTIGATION_ROLES)
    end
    define(capability: REPORT, name: "submit_investigation", effects: %i[internal_write], risk: :low, essential: true,
           default: :allow, maximum_autonomy: :permanent, durations: READ, roles: INVESTIGATION_ROLES)
    define(capability: MANAGE, name: "dry_run", effects: %i[external_write], risk: :medium,
           default: :ask, maximum_autonomy: :invocation, durations: INVOCATION)
    %w[create update pause resume acknowledge].each do |name|
      define(capability: MANAGE, name: name, effects: %i[internal_write persistent_autonomy], risk: :medium,
             default: :ask, maximum_autonomy: :invocation, durations: INVOCATION)
    end
    define(capability: MANAGE, name: "run_now", effects: %i[external_write], risk: :medium,
           default: :ask, maximum_autonomy: :invocation, durations: INVOCATION)
    define(capability: MANAGE, name: "investigate", effects: %i[internal_write persistent_autonomy], risk: :medium,
           default: :ask, maximum_autonomy: :invocation, durations: INVOCATION)
  end
end
