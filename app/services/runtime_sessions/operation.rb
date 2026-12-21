require "securerandom"

module RuntimeSessions
  # Gives provider operations a durable, bounded lifecycle without assuming
  # that the MCP/HTTP connection outlives the provider call. The provider may
  # finish after the caller's wait budget; that late result is still recorded.
  class Operation
    # The caller wait is deliberately much shorter than the provider's durable
    # execution budget. A slow provider must remain pollable after the MCP
    # request returns instead of becoming eligible for reconciliation at the
    # same instant.
    DEFAULT_TIMEOUT = 45.seconds
    DEFAULT_PROVIDER_DEADLINE = 5.minutes
    HEARTBEAT_INTERVAL = 5.seconds
    HEARTBEAT_STALE_AFTER = 15.seconds
    # After the durable deadline a stale-heartbeat operation is only abandoned
    # on conclusive evidence (the provider resource is gone) until this grace
    # elapses; then the expired deadline itself is the terminal evidence.
    EXPIRY_GRACE = 2.minutes
    LOG_LIMIT = 100

    Result = Data.define(:status, :value, :error) do
      def succeeded? = status == :succeeded
      def timed_out? = status == :timed_out
    end

    def self.current(session)
      session.metadata.fetch("runtime_operation", nil)
    end

    def self.logs(session)
      Array(session.metadata["runtime_operation_logs"])
    end

    # Classifies an active operation. Exactly one of:
    #   :live_owned     - heartbeat fresh; an owner is renewing the operation
    #   :live_uncertain - heartbeat stale but the durable deadline has not
    #                     elapsed (e.g. after a worker restart); never abandoned
    #   :expired        - deadline elapsed and heartbeat stale
    #   :inactive       - no active operation
    def self.classify(operation)
      return :inactive unless operation&.fetch("state", nil) == "active"
      return :live_owned unless heartbeat_stale?(operation)
      return :live_uncertain unless deadline_elapsed?(operation)

      :expired
    end

    # Abandons an expired operation only on conclusive terminal evidence: the
    # provider resource is gone, or the durable deadline plus grace elapsed
    # with no live owner. A live or unreachable provider inside the grace
    # keeps the operation and its fence. The transition re-checks under the
    # session lock, so concurrent reconcilers produce a single winner and a
    # heartbeat that arrived meanwhile wins over reconciliation.
    def self.reconcile_expired!(session)
      operation = current(session)
      return operation unless classify(operation) == :expired

      evidence = terminal_evidence(session, operation)
      return operation unless evidence

      lease_id = nil
      transitioned = false

      session.with_lock do
        session.reload(lock: true)
        operation = current(session)
        next unless classify(operation) == :expired

        kind = operation.fetch("kind", "runtime")
        gone = evidence == :provider_gone
        message = "#{kind} provider operation #{gone ? 'lost its provider resource' : 'exceeded its durable deadline'}"
        operation = operation.merge(
          "state" => "timed_out",
          "completed_at" => Time.current.iso8601,
          "outcome" => gone ? "provider_gone" : "provider_deadline_exceeded",
          "error" => message
        )
        metadata = session.metadata.deep_dup
        logs = Array(metadata["runtime_operation_logs"]).last(LOG_LIMIT - 1)
        logs << {
          "at" => Time.current.iso8601,
          "operation_id" => operation.fetch("id"),
          "message" => I18n.t(
            gone ? "mcp.runtime_operation.reconciliation_provider_gone" : "mcp.runtime_operation.reconciliation_released_fence",
            message: message
          )
        }
        metadata["runtime_operation"] = operation
        metadata["runtime_operation_logs"] = logs
        attributes = { metadata: metadata }
        # An already-terminal session stays as it is; reconciliation never
        # rewrites a stopped or failed session.
        attributes.merge!(state: "failed", last_error: message) unless session.state.in?(%w[stopping stopped failed])
        session.update!(attributes)
        lease_id = operation["lease_id"]
        transitioned = true
      end

      release_lease(session, lease_id) if transitioned
      current(session.reload)
    end

    def self.terminal_evidence(session, operation)
      return :provider_gone if RuntimeSessions::LivenessReconciler.probe(session) == :dead
      return :deadline_expired if durable_expiry_grace_elapsed?(operation)

      nil
    end

    def self.durable_expiry_grace_elapsed?(operation)
      Time.iso8601(operation.fetch("deadline_at")) + EXPIRY_GRACE <= Time.current
    rescue ArgumentError, KeyError
      true
    end

    def self.deadline_elapsed?(operation)
      deadline = operation["deadline_at"]
      deadline.blank? || Time.iso8601(deadline) <= Time.current
    rescue ArgumentError
      true
    end

    def self.heartbeat_stale?(operation)
      heartbeat = operation["heartbeat_at"]
      heartbeat.blank? || Time.iso8601(heartbeat) <= HEARTBEAT_STALE_AFTER.ago
    rescue ArgumentError
      true
    end

    # An operation holds the provider fence until reconciliation records
    # terminal evidence; an expired but unproven one is still active.
    def self.provider_call_active?(operation)
      operation&.fetch("state", nil) == "active"
    end

    def self.release_lease(session, lease_id)
      return if lease_id.blank?

      lease = session.runtime_control_leases.find_by(id: lease_id)
      lease&.release! if lease&.state == "active"
    end
    private_class_method :deadline_elapsed?, :heartbeat_stale?, :release_lease, :terminal_evidence, :durable_expiry_grace_elapsed?

    def initialize(session:, kind:, timeout: DEFAULT_TIMEOUT, lease: nil, active_state: nil, clear_error: false,
                   supersede: false, success_state: "running", provider_deadline: DEFAULT_PROVIDER_DEADLINE)
      @session = session
      @kind = kind.to_s
      @timeout = timeout
      @lease = lease
      @clear_error = clear_error
      @supersede = supersede
      @success_state = success_state
      @active_state = active_state
      @provider_deadline = provider_deadline
    end

    # Another operation on the session is still within its deadline (F147).
    class AlreadyActive < StandardError; end

    BACKGROUND_THREADS = Set.new
    BACKGROUND_THREADS_LOCK = Mutex.new

    # The provider call, its heartbeat and a late completion run on threads
    # that outlive #call by design. Listing them lets the test suite drain
    # them between examples, so one example's provider never writes into the
    # next example's database state (spec/support/runtime_operation_threads.rb).
    def self.background_threads
      BACKGROUND_THREADS_LOCK.synchronize do
        BACKGROUND_THREADS.select!(&:alive?)
        BACKGROUND_THREADS.to_a
      end
    end

    def call(on_superseded: nil, &provider_call)
      operation = begin_operation!
      queue = Queue.new
      stop_heartbeat = Queue.new
      heartbeat_thread = start_heartbeat(operation, stop_heartbeat)
      thread = background do
        ActiveRecord::Base.connection_pool.with_connection do
          queue << [ :succeeded, call_provider_with_control(&provider_call) ]
        end
      rescue Exception => error # rubocop:disable Lint/RescueException
        queue << [ :failed, error ]
      ensure
        # Signalled, never killed: a kill can land inside the heartbeat's
        # row-lock transaction and leave its connection mid-transaction.
        stop_heartbeat << true
        heartbeat_thread.join
      end

      begin
        if thread.join(@timeout)
          status, value = queue.pop
          return finish(operation, status, value, late: false, on_superseded: on_superseded)
        end
        mark_timed_out!(operation)
      rescue Exception # rubocop:disable Lint/RescueException
        # Caller cancellation must not orphan a still-running provider call:
        # a detached finisher records its result and releases the lease.
        detach_late_finisher(thread, queue, operation, on_superseded) if thread.alive?
        raise
      end

      detach_late_finisher(thread, queue, operation, on_superseded)
      Result.new(status: :timed_out, value: nil, error: timeout_message)
    ensure
      # The lease is the provider operation's lifecycle fence. It is released
      # only once the provider call is finished; while it is still running the
      # detached finisher (or reconciliation) owns the release.
      release_lease! unless thread&.alive?
    end

    # Records a provider resource that disappeared while its database record
    # still claimed to be running. The update is guarded by the active
    # operation id, keeping the failed transition and its diagnostics bound to
    # the caller that won startup serialization.
    def record_stale!(error)
      message = "#{error.class}: #{error.message}"
      operation = self.class.current(session_record)
      return false unless operation

      persist(
        operation.merge("recovery_error" => message),
        "#{@kind} found a stale running session; transitioned it to failed before recovery: #{message}",
        state: "failed",
        error: message,
        require_current: true
      )
    end

    def record_cleanup!(message)
      operation = self.class.current(session_record)
      return false unless operation

      append_log(operation.fetch("id"), message)
      true
    end

    private

    def begin_operation!
      now = Time.current
      operation = {
        "id" => SecureRandom.uuid,
        "kind" => @kind,
        "state" => "active",
        "started_at" => now.iso8601,
        "caller_timeout_at" => (now + @timeout).iso8601,
        "deadline_at" => (now + @provider_deadline).iso8601,
        "heartbeat_at" => now.iso8601,
        "success_state" => @success_state,
        "lease_id" => @lease&.id
      }.compact
      # Checked under the session lock, not only by the caller beforehand:
      # two callers that both saw no active operation would otherwise both
      # begin one, the second overwriting the first, and run the provider
      # twice (F147).
      began = persist(
        operation,
        "#{@kind} provider operation started",
        state: @active_state,
        error: @clear_error ? nil : :unchanged,
        require_idle: !@supersede,
        supersede: @supersede,
        validate_lease: true
      )
      raise AlreadyActive, "a #{@kind} provider operation is already running for this session" unless began

      operation
    end

    # Provider mutation and operator abort serialize on a control barrier so an
    # abort either revokes before dispatch or returns only after an already
    # dispatched mutation finishes. The RuntimeSession row stays unlocked,
    # allowing timeout state and late results to remain durable.
    def call_provider_with_control
      return yield unless @lease

      RuntimeSessions::ControlBarrier.call(@session) do
        RuntimeControlLease.require_active_operation_control!(@lease)
        yield
      end
    end

    def detach_late_finisher(thread, queue, operation, on_superseded)
      Thread.new do
        thread.join
        status, value = queue.pop
        ActiveRecord::Base.connection_pool.with_connection do
          finish(operation, status, value, late: true, on_superseded: on_superseded)
        rescue StandardError => error
          Rails.logger.warn("[RuntimeSessions::Operation] late completion failed for #{operation['id']}: #{error.class}: #{error.message}")
        ensure
          release_lease!
        end
      end
    end

    def mark_timed_out!(operation)
      operation = operation.merge(
        "caller_timed_out_at" => Time.current.iso8601,
        "outcome" => "provider_still_running",
        "error" => timeout_message
      )
      persist(operation, "#{@kind} caller timed out; provider operation remains fenced until completion or stop supersedes it", error: nil, require_current: true)
    end

    def finish(operation, status, value, late:, on_superseded:)
      current_operation = self.class.current(session_record)
      current_id = current_operation&.fetch("id", nil)
      if current_id != operation.fetch("id")
        record_superseded_completion(operation, status, value, on_superseded)
        return Result.new(status: status, value: status == :succeeded ? value : nil, error: status == :failed ? value : nil)
      end

      # Superseded cleanup may have acknowledged this generation while the
      # current provider call was still finishing. Continue from the durable
      # value so a stale in-memory waiting list cannot restore that fence.
      operation = current_operation

      # Monotonic: once reconciliation (or any other winner) moved this
      # operation out of `active`, a late provider result is quarantined. It
      # is logged and its resource cleaned up, but it can never turn the
      # terminal session usable again.
      return quarantine_late_result(operation, status, value, on_superseded) unless operation["state"] == "active"

      if operation["superseded_operation_ids"].present?
        return defer_superseding_completion(operation, status, value)
      end

      if status == :succeeded
        outcome = late ? "late_succeeded" : "succeeded"
        completed = operation.merge("state" => "completed", "completed_at" => Time.current.iso8601, "outcome" => outcome)
        persist(completed, "#{@kind} provider operation #{outcome.tr('_', ' ')}", state: @success_state, error: nil, result: value, require_current: true)
        Result.new(status: :succeeded, value: value, error: nil)
      else
        error = value
        message = "#{error.class}: #{error.message}"
        outcome = late ? "late_failed" : "failed"
        completed = operation.merge("state" => "completed", "completed_at" => Time.current.iso8601, "outcome" => outcome, "error" => message)
        persist(completed, "#{@kind} provider operation #{outcome.tr('_', ' ')}: #{message}", state: "failed", error: message, require_current: true)
        Result.new(status: :failed, value: nil, error: error)
      end
    rescue ActiveRecord::RecordNotFound
      Result.new(status: status, value: value, error: status == :failed ? value : nil)
    end

    def quarantine_late_result(operation, status, value, cleanup)
      outcome = status == :succeeded ? "late success" : "late failure: #{value.class}: #{value.message}"
      cleanup_message = ""
      if cleanup && status == :succeeded
        begin
          cleanup.call(value)
          cleanup_message = "; quarantined resource cleaned up"
        rescue StandardError => error
          cleanup_message = "; cleanup failed: #{error.class}: #{error.message}"
        end
      end
      append_log(operation.fetch("id"), "#{@kind} provider operation completed after it was #{operation['state']} (#{outcome}); result quarantined#{cleanup_message}")
      Result.new(status: status, value: nil, error: status == :failed ? value : nil)
    end

    def record_superseded_completion(operation, status, value, cleanup)
      outcome = status == :succeeded ? "late success" : "late failure: #{value.class}: #{value.message}"
      cleanup_message = nil
      cleanup_error = nil
      if cleanup
        begin
          cleanup.call(value)
          cleanup_message = "; superseded resource cleaned up"
        rescue StandardError => error
          cleanup_error = "#{error.class}: #{error.message}"
          cleanup_message = "; cleanup failed: #{error.class}: #{error.message}"
        end
      end
      completion_message = "#{@kind} provider operation completed after supersession (#{outcome})#{cleanup_message}"
      acknowledged = acknowledge_superseded_completion(
        operation.fetch("id"), cleanup_error: cleanup_error, completion_message: completion_message
      )
      append_log(operation.fetch("id"), completion_message) unless acknowledged
    end

    def defer_superseding_completion(operation, status, value)
      error = value if status == :failed
      message = "#{error.class}: #{error.message}" if error
      deferred = operation.merge(
        "provider_completed_at" => Time.current.iso8601,
        "provider_completion_status" => status.to_s,
        "outcome" => "awaiting_superseded_completion"
      )
      deferred["error"] = message if message
      persist(
        deferred,
        "#{@kind} provider operation completed; waiting for superseded provider cleanup",
        state: @active_state,
        error: message || nil,
        result: status == :succeeded ? value : nil,
        require_current: true
      )
      Result.new(status: status, value: status == :succeeded ? value : nil, error: error)
    end

    def acknowledge_superseded_completion(operation_id, cleanup_error:, completion_message:)
      session = session_record
      session.with_lock do
        session.reload(lock: true)
        metadata = session.metadata.deep_dup
        current = metadata["runtime_operation"]
        waiting = Array(current&.fetch("superseded_operation_ids", nil))
        next false unless current&.fetch("state", nil) == "active" && waiting.include?(operation_id)

        waiting.delete(operation_id)
        current = current.merge("superseded_operation_ids" => waiting)
        if cleanup_error
          current = current.merge("superseded_cleanup_error" => cleanup_error)
        end
        logs = Array(metadata["runtime_operation_logs"]).last(LOG_LIMIT - 1)
        logs << { "at" => Time.current.iso8601, "operation_id" => operation_id, "message" => completion_message }
        metadata["runtime_operation_logs"] = logs
        unless waiting.empty? && current["provider_completed_at"].present?
          metadata["runtime_operation"] = current
          session.update!(metadata: metadata)
          next true
        end

        succeeded = current["provider_completion_status"] == "succeeded" && current["superseded_cleanup_error"].blank?
        outcome = if current["superseded_cleanup_error"].present?
          "superseded_cleanup_failed"
        elsif succeeded
          "succeeded"
        else
          "failed"
        end
        current = current.merge("state" => "completed", "completed_at" => Time.current.iso8601, "outcome" => outcome)
        logs = Array(metadata["runtime_operation_logs"]).last(LOG_LIMIT - 1)
        logs << {
          "at" => Time.current.iso8601,
          "operation_id" => current.fetch("id"),
          "message" => I18n.t(
            "mcp.runtime_operation.completed_after_cleanup",
            kind: current.fetch("kind", "runtime"), outcome: outcome
          )
        }
        metadata["runtime_operation"] = current
        metadata["runtime_operation_logs"] = logs
        session.update!(
          metadata: metadata,
          state: succeeded ? current.fetch("success_state", "running") : "failed",
          last_error: succeeded ? nil : (current["superseded_cleanup_error"] || current["error"])
        )
        RuntimeControlLease.revoke_for_stop!(runtime_session: session) if succeeded && current.fetch("success_state", "running") == "stopped"
        true
      end
    rescue ActiveRecord::RecordNotFound
      false
    end

    def start_heartbeat(operation, stop)
      background do
        until stop.pop(timeout: HEARTBEAT_INTERVAL.to_f)
          alive = ActiveRecord::Base.connection_pool.with_connection do
            touch_heartbeat(operation.fetch("id"))
          end
          break unless alive
        end
      end
    end

    def background(&block)
      thread = Thread.new(&block)
      BACKGROUND_THREADS_LOCK.synchronize do
        BACKGROUND_THREADS.select!(&:alive?)
        BACKGROUND_THREADS << thread
      end
      thread
    end

    def touch_heartbeat(operation_id)
      session = session_record
      session.with_lock do
        session.reload(lock: true)
        metadata = session.metadata.deep_dup
        operation = metadata["runtime_operation"]
        next false unless operation&.fetch("state", nil) == "active"

        current_id = operation.fetch("id", nil)
        superseded_ids = Array(operation["superseded_operation_ids"])
        next false unless current_id == operation_id || superseded_ids.include?(operation_id)

        metadata["runtime_operation"] = operation.merge("heartbeat_at" => Time.current.iso8601)
        session.update!(metadata: metadata)
        renew_lease
        true
      end
    rescue ActiveRecord::RecordNotFound
      false
    rescue StandardError => error
      Rails.logger.warn("[RuntimeSessions::Operation] heartbeat update failed for #{operation_id}: #{error.class}: #{error.message}")
      true
    end

    # The lifecycle lease lives exactly as long as its owner keeps the
    # operation alive; a slow startup must not outlive its own 30s lease.
    def renew_lease
      return unless @lease

      @lease.reload
      @lease.renew! if @lease.state == "active" && @lease.owner == "agent"
    rescue RuntimeControlLease::NotRenewable, ActiveRecord::RecordNotFound
      nil
    end

    def append_log(operation_id, message)
      session = session_record
      session.with_lock do
        session.reload(lock: true)
        metadata = session.metadata.deep_dup
        logs = Array(metadata["runtime_operation_logs"]).last(LOG_LIMIT - 1)
        logs << { "at" => Time.current.iso8601, "operation_id" => operation_id, "message" => message }
        metadata["runtime_operation_logs"] = logs
        session.update!(metadata: metadata)
      end
    end

    def persist(operation, log_message, state: nil, error: :unchanged, result: nil, require_current: false, require_idle: false,
                supersede: false, validate_lease: false)
      session = session_record
      session.with_lock do
        session.reload(lock: true)
        RuntimeControlLease.require_active_operation_control!(@lease) if validate_lease && @lease
        metadata = session.metadata.deep_dup
        next false if require_current && metadata.dig("runtime_operation", "id") != operation.fetch("id")
        if require_idle
          existing = metadata["runtime_operation"]
          next false if existing&.fetch("state", nil) == "active"
        end
        existing = metadata["runtime_operation"]
        if supersede && existing&.fetch("state", nil) == "active"
          next false if existing.fetch("kind", nil) == @kind

          operation["superseded_operation_ids"] = Array(existing["superseded_operation_ids"]) + [ existing.fetch("id") ]
          logs = Array(metadata["runtime_operation_logs"]).last(LOG_LIMIT - 2)
          logs << {
            "at" => Time.current.iso8601,
            "operation_id" => existing.fetch("id"),
            "message" => I18n.t(
              "mcp.runtime_operation.superseded",
              previous_kind: existing.fetch("kind", "runtime"), kind: @kind
            )
          }
          metadata["runtime_operation_logs"] = logs
        end

        logs = Array(metadata["runtime_operation_logs"]).last(LOG_LIMIT - 1)
        logs << { "at" => Time.current.iso8601, "operation_id" => operation.fetch("id"), "message" => log_message }
        metadata["runtime_operation"] = operation
        metadata["runtime_operation_logs"] = logs
        metadata.merge!(result.to_h.deep_stringify_keys) if result.respond_to?(:to_h)
        attributes = { metadata: metadata }
        attributes[:state] = state if state
        attributes[:last_error] = error unless error == :unchanged
        session.update!(attributes)
        RuntimeControlLease.revoke_for_stop!(runtime_session: session) if state == "stopped"
        true
      end
    end

    # Provider, heartbeat, and late-finisher threads must not share one mutable
    # Active Record instance. A concurrent attribute assignment can otherwise
    # make `with_lock` reject the record before its transaction even begins.
    def session_record
      @session.class.find(@session.id)
    end

    def timeout_message
      "#{@kind} provider operation timed out after #{@timeout.to_f.round(3)}s"
    end

    def release_lease!
      @lease&.reload
      @lease&.release! if @lease&.state == "active"
    rescue ActiveRecord::RecordNotFound
      nil
    end
  end
end
