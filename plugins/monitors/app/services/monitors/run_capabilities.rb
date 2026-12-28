module Monitors
  # What a run needs from the worker that executes it, and whether a worker
  # offers it. A worker advertises dimension => tokens; a run needs every
  # token it names.
  module RunCapabilities
    # The union of what steps that can execute during the run need. A valid
    # temporary disable may expire after placement but before its step runs,
    # so its capabilities are reserved for the entire run.
    def self.required_for(version, now: Time.current)
      (version.steps + version.teardown_steps).each_with_object({}) do |step, needs|
        next unless StepState.enabled?(step, now: now) || StepState.temporarily_disabled?(step)

        type = StepTypes.fetch(step["type"])
        next unless type

        type.required_capabilities(step["config"].to_h).each { |dimension, tokens| needs[dimension] = (needs[dimension] || []) | tokens }
      end
    end

    def self.satisfied?(required, offered)
      offered = normalize(offered)
      required.to_h.all? { |dimension, tokens| (Array(tokens) - Array(offered[dimension.to_s])).empty? }
    end

    # A worker's capabilities as a string-keyed hash. A JSON column can hand
    # back the JSON text instead of the hash it holds.
    def self.normalize(offered)
      offered = JSON.parse(offered) if offered.is_a?(String)
      offered.respond_to?(:to_h) ? offered.to_h.stringify_keys : {}
    rescue JSON::ParserError
      {}
    end

    # Hostnames of the live workers that can run `required`.
    def self.capable_hostnames(required)
      Syrus::Host::InstanceWorkers.fresh.select { |worker| satisfied?(required, worker.capabilities) }.map(&:hostname)
    end
  end
end
