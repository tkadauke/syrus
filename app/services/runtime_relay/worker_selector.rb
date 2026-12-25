module RuntimeRelay
  # Chooses a connected relay daemon whose worker satisfies a provider's
  # capability requirement, using the same os/arch/toolchain/runtime tokens
  # WorkerCapabilities reports.
  module WorkerSelector
    WILDCARD = TargetGraph::ExecutionCapabilities::CONFLICTING_WILDCARD

    module_function

    def candidates(requirement)
      required = normalize(requirement)
      RuntimeRelayDaemon.connected.order(:worker_key).select do |daemon|
        satisfies?(normalize(daemon.capabilities), required)
      end
    end

    # The preferred worker when it still qualifies, else the qualifying worker
    # carrying the fewest sessions. Nil when no connected worker qualifies.
    def select(requirement, prefer: nil)
      list = candidates(requirement)
      return nil if list.empty?

      loads = session_loads
      list.find { |daemon| daemon.worker_key == prefer.to_s } ||
        list.min_by { |daemon| [ loads.fetch(daemon.worker_key, 0), daemon.worker_key ] }
    end

    # Sessions per worker, derived from persisted RuntimeSession ownership so
    # it is current the moment a session is assigned (the daemon's own session
    # list is only reported at handshake).
    def session_loads
      RuntimeSession.active.select(:id, :metadata).filter_map(&:relay_worker_key).tally
    end

    def satisfies?(worker_capabilities, required)
      required.all? do |dimension, values|
        offered = Array(worker_capabilities[dimension]).map(&:to_s)
        Array(values).all? do |value|
          value.to_s == WILDCARD || offered.include?(WILDCARD) || offered.include?(value.to_s)
        end
      end
    end

    def normalize(raw)
      WorkerCapabilities.normalize(raw || {})
    end
  end
end
