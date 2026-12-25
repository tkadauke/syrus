module Monitors
  # How long a step may take, from its configuration: the step's own timeout
  # or deadline, or the duration of a wait. Nil when the step type has none.
  module StepDeadline
    def self.for_step(step)
      type = StepTypes.fetch(step["type"])
      return unless type

      config = type.normalize_config(step["config"].is_a?(Hash) ? step["config"] : {})
      keys = type.deadline_keys
      keys = %w[duration_ms] if type.type_name == "wait"
      values = keys.filter_map { |key| config[key] if config[key].is_a?(Integer) }
      values.sum if values.any?
    end

    # The sum of the deadlines of a definition's steps, in milliseconds, or nil
    # when no step has one.
    def self.for_steps(steps)
      values = Array(steps).filter_map { |step| for_step(step) if step.is_a?(Hash) && step["enabled"] != false }
      values.sum if values.any?
    end
  end
end
