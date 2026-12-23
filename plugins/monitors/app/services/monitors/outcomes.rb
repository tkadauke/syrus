module Monitors
  # The typed outcome of one step and the fields each outcome carries
  # (DOC-49 4.4). The runner classifies a failure where it happens and sends
  # the outcome with its fields; nothing downstream reads a message to decide
  # what happened.
  module Outcomes
    Outcome = Data.define(:name, :fields, :failing) do
      def failing? = failing
    end

    SKIP_REASONS = %w[earlier_step_failed step_disabled].freeze

    REGISTRY = [
      Outcome.new(name: "passed", fields: [].freeze, failing: false),
      Outcome.new(name: "assertion_failed", fields: %w[assertion expected actual observed_at].freeze, failing: true),
      Outcome.new(name: "timeout", fields: %w[deadline last_state].freeze, failing: true),
      Outcome.new(name: "unreachable", fields: %w[host error_class].freeze, failing: true),
      Outcome.new(name: "auth_failed", fields: %w[credential].freeze, failing: true),
      Outcome.new(name: "script_error", fields: %w[error_class stack].freeze, failing: true),
      Outcome.new(name: "setup_failed", fields: %w[subject].freeze, failing: true),
      Outcome.new(name: "skipped", fields: %w[reason].freeze, failing: false)
    ].index_by(&:name).freeze

    def self.names = REGISTRY.keys
    def self.fetch(name) = REGISTRY[name.to_s]
    def self.failing?(name) = fetch(name)&.failing? || false

    # The fields a value must carry to be a valid instance of `name`: every
    # declared field present, and no other.
    def self.fields_valid?(name, fields)
      outcome = fetch(name)
      return false unless outcome && fields.is_a?(Hash)

      fields.keys.map(&:to_s).sort == outcome.fields.sort && skip_reason_valid?(outcome, fields)
    end

    def self.skip_reason_valid?(outcome, fields)
      outcome.name != "skipped" || SKIP_REASONS.include?(fields["reason"] || fields[:reason])
    end
  end
end
