module RuntimeSessions
  # Reconciles durable RuntimeSession state with the provider resource it
  # represents. A definitive negative probe is terminal; probe transport
  # failures remain retryable so a busy worker or relay cannot falsely kill a
  # healthy session.
  class LivenessReconciler
    LIVE_STATES = %w[building running idle].freeze
    PROBE_TIMEOUT = 1.second
    PROBE_ATTEMPTS = 2
    LIVE_CACHE_TTL = 2.seconds
    MAX_CONCURRENCY = 4
    DIAGNOSTIC_KEY = "runtime_liveness"
    @live_cache = {}
    @live_cache_lock = Mutex.new

    Result = Data.define(:status, :error) do
      def live? = status == :live
      def dead? = status == :dead
      def inconclusive? = status == :inconclusive
    end

    class << self
      def reconcile!(session, diagnostic_error: nil, use_cache: true)
        applicable = false
        operation_active = false
        cached_live = false
        probed_operation_id = nil
        session.with_lock do
          session.reload(lock: true)
          applicable = LIVE_STATES.include?(session.state)
          if applicable
            operation_active = diagnostic_error.nil? &&
              RuntimeSessions::Operation.provider_call_active?(RuntimeSessions::Operation.current(session))
            cached_live = use_cache && live_cached?(session)
            probed_operation_id = operation_id(session)
          end
        end
        return Result.new(status: :not_applicable, error: nil) unless applicable
        return Result.new(status: :live, error: nil) if operation_active || cached_live

        relay = relay_status(session)
        if relay && !relay.live?
          error = RuntimeRelay::Disconnected.new(relay.message)
          if relay.dead?
            return superseded_result unless mark_dead!(session, error, probed_operation_id)

            return Result.new(status: :dead, error: error)
          end
          return superseded_result unless record_inconclusive!(session, error, probed_operation_id)

          return Result.new(status: :inconclusive, error: error)
        end

        provider_class = RuntimeSessionProviders.for(session.provider_key)
        failure = nil
        PROBE_ATTEMPTS.times do
          invocation = Syrus::PluginInvocation.call(
            extension_point: :runtime_session_provider,
            provider: provider_class,
            operation: :session_live?,
            timeout: PROBE_TIMEOUT,
            on_decline: false
          ) { provider_class.new.session_live?(session.id) }

          if invocation == true
            return superseded_result unless apply_live!(session, probed_operation_id)

            return Result.new(status: :live, error: nil)
          end
          if invocation == false
            error = diagnostic_error || RuntimeSessionProviders::ConfigurationError.new(
              "#{session.display_name} provider resource is missing or no longer reachable"
            )
            return superseded_result unless mark_dead!(session, error, probed_operation_id)

            return Result.new(status: :dead, error: error)
          end

          failure = invocation
        end

        error = failure_error(failure)
        return superseded_result unless record_inconclusive!(session, error, probed_operation_id)

        Result.new(status: :inconclusive, error: error)
      rescue RuntimeSessionProviders::ConfigurationError => error
        return superseded_result unless record_inconclusive!(session, error, probed_operation_id)

        Result.new(status: :inconclusive, error: error)
      end

      # Probes the provider resource without persisting anything. Returns
      # :live, :dead (conclusive negative), or :inconclusive (transport
      # failure, decline, or misconfiguration), so callers that own their own
      # transition (operation reconciliation) can act only on conclusive
      # evidence.
      def probe(session)
        relay = relay_status(session)
        return (relay.dead? ? :dead : :inconclusive) if relay && !relay.live?

        provider_class = RuntimeSessionProviders.for(session.provider_key)
        PROBE_ATTEMPTS.times do
          invocation = Syrus::PluginInvocation.call(
            extension_point: :runtime_session_provider,
            provider: provider_class,
            operation: :session_live?,
            timeout: PROBE_TIMEOUT,
            on_decline: false
          ) { provider_class.new.session_live?(session.id) }
          return :live if invocation == true
          return :dead if invocation == false
        end
        :inconclusive
      rescue StandardError
        :inconclusive
      end

      def reconcile_all!(sessions)
        candidates = sessions.select { |session| LIVE_STATES.include?(session.state) }
        candidates.each_slice(MAX_CONCURRENCY) do |slice|
          threads = slice.map do |session|
            Thread.new do
              reconcile!(session)
            rescue StandardError
              # Listing and session selection are read paths. A database or
              # provider-boundary failure for one candidate must not make the
              # entire list unavailable; the next request will retry it.
              nil
            ensure
              ActiveRecord::Base.connection_handler.clear_active_connections!
            end
          end
          threads.each(&:join)
        end
        sessions
      end

      # Forgets every live verdict this process remembers, so the next
      # reconcile of any session asks its provider again.
      def clear_live_cache!
        @live_cache_lock.synchronize { @live_cache.clear }
      end

      private

      # A session owned by a relay daemon is only as reachable as that daemon.
      # Checking the daemon first means a disconnected worker yields a clear
      # inconclusive/dead answer instead of a provider call that hangs.
      def relay_status(session)
        key = session.relay_worker_key
        RuntimeRelay.liveness_for(key) if key
      end

      def operation_id(session)
        RuntimeSessions::Operation.current(session)&.fetch("id", nil)
      end

      def superseded_result
        Result.new(status: :superseded, error: nil)
      end

      def cache_key(session) = "runtime_session_liveness:#{session.id}:#{session.updated_at.to_f}"

      def live_cached?(session)
        return true if Rails.cache.read(cache_key(session))

        @live_cache_lock.synchronize do
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @live_cache.delete_if { |_key, expires_at| expires_at <= now }
          expires_at = @live_cache[cache_key(session)]
          expires_at && expires_at > now
        end
      end

      def cache_live!(session)
        Rails.cache.write(cache_key(session), true, expires_in: LIVE_CACHE_TTL)
        @live_cache_lock.synchronize do
          @live_cache[cache_key(session)] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LIVE_CACHE_TTL.to_f
        end
      end

      def failure_error(failure)
        return RuntimeSessionProviders::ConfigurationError.new("runtime provider liveness probe failed") unless failure

        klass = failure.exception_class.to_s.safe_constantize
        klass = RuntimeSessionProviders::ConfigurationError unless klass&.<=(StandardError)
        klass.new(failure.message.presence || "runtime provider liveness probe #{failure.reason}")
      end

      def mark_dead!(session, error, probed_operation_id)
        applied = persist_diagnostic!(session, status: "dead", error: error, terminal: true,
          probed_operation_id:)
        return false unless applied

        Rails.cache.delete(cache_key(session))
        @live_cache_lock.synchronize { @live_cache.delete(cache_key(session)) }
        true
      end

      def record_inconclusive!(session, error, probed_operation_id)
        persist_diagnostic!(session, status: "inconclusive", error: error, terminal: false,
          probed_operation_id:)
      end

      def apply_live!(session, probed_operation_id)
        session.with_lock do
          session.reload(lock: true)
          next false unless LIVE_STATES.include?(session.state)
          next false unless operation_id(session) == probed_operation_id

          cache_live!(session)
          diagnostic = session.metadata[DIAGNOSTIC_KEY]
          next true unless diagnostic&.fetch("status", nil) == "inconclusive"

          metadata = session.metadata.deep_dup
          metadata.delete(DIAGNOSTIC_KEY)
          session.update!(metadata: metadata)
          true
        end
      end

      def persist_diagnostic!(session, status:, error:, terminal:, probed_operation_id:)
        message = "#{error.class}: #{error.message}"
        session.with_lock do
          session.reload(lock: true)
          next false unless LIVE_STATES.include?(session.state)
          next false unless operation_id(session) == probed_operation_id

          metadata = session.metadata.deep_dup
          metadata[DIAGNOSTIC_KEY] = {
            "status" => status,
            "checked_at" => Time.current.iso8601,
            "error_class" => error.class.name,
            "message" => error.message
          }
          attributes = { metadata: metadata }
          attributes.merge!(state: "failed", last_error: message) if terminal
          session.update!(attributes)
          true
        end
      end
    end
  end
end
