module RuntimeSessions
  # Fences a synchronous provider call (snapshot, inspect, input, launch,
  # artifact capture, wait) with the lifecycle identity that authorized it.
  # If the session reached a terminal state, or a different operation
  # generation took over, while the provider was answering, the answer is
  # stale diagnostic evidence: it is recorded (identifiers and timestamps
  # only, never the payload) and never returned, so a terminal session cannot
  # briefly expose late provider output such as a transient DOM.
  class ResultFence
    TERMINAL_STATES = %w[failed stopping stopped].freeze
    LOG_LIMIT = RuntimeSessions::Operation::LOG_LIMIT

    Verdict = Data.define(:usable, :reason, :state, :operation_id, :last_error) do
      def usable? = usable
    end

    # Snapshot of the identity under which the call was authorized.
    attr_reader :operation_id, :started_at

    def self.open(session)
      new(session.reload)
    end

    def initialize(session)
      @session = session
      @operation_id = RuntimeSessions::Operation.current(session)&.fetch("id", nil)
      @started_at = Time.current
    end

    # Checked before dispatch: a terminal session never reaches the provider.
    def admit
      session = @session.reload
      return Verdict.new(usable: true, reason: nil, state: session.state, operation_id: operation_id, last_error: nil) unless TERMINAL_STATES.include?(session.state)

      verdict(session, "session_terminal")
    end

    # Checked after the provider answered. Records stale evidence on failure.
    def settle(kind)
      session = @session.reload
      reason = if TERMINAL_STATES.include?(session.state)
        "session_terminal"
      elsif RuntimeSessions::Operation.current(session)&.fetch("id", nil) != operation_id
        "operation_generation_changed"
      end
      return Verdict.new(usable: true, reason: nil, state: session.state, operation_id: operation_id, last_error: nil) unless reason

      verdict(session, reason).tap { |result| record_stale!(session, kind, result) }
    end

    private

    def verdict(session, reason)
      Verdict.new(
        usable: false, reason: reason, state: session.state,
        operation_id: RuntimeSessions::Operation.current(session)&.fetch("id", nil),
        last_error: session.last_error
      )
    end

    def record_stale!(session, kind, verdict)
      session.with_lock do
        session.reload(lock: true)
        metadata = session.metadata.deep_dup
        logs = Array(metadata["runtime_operation_logs"]).last(LOG_LIMIT - 1)
        logs << {
          "at" => Time.current.iso8601,
          "operation_id" => operation_id || verdict.operation_id,
          "message" => I18n.t(
            "mcp.runtime_operation.stale_provider_result",
            kind: kind, state: session.state, reason: verdict.reason,
            started_at: started_at.iso8601
          )
        }
        metadata["runtime_operation_logs"] = logs
        session.update!(metadata: metadata)
      end
    rescue ActiveRecord::RecordNotFound
      nil
    end
  end
end
