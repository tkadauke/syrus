module RuntimeRelay
  # The plugin-facing handle on one worker's relay (Syrus::Host::RuntimeRelay).
  # Callable from any server process: the web process, the chat sidecar, a job.
  class WorkerRelay
    POLL_INTERVAL = 0.02
    MAX_POLL_INTERVAL = 0.25

    attr_reader :worker_key

    def initialize(worker_key)
      @worker_key = worker_key.to_s
    end

    def daemon = RuntimeRelayDaemon.find_by(worker_key: worker_key)
    def connected? = !!daemon&.connected?
    def capabilities = daemon&.capabilities || {}
    def handlers = Array(daemon&.handlers)
    def sessions = Array(daemon&.sessions)
    def liveness = Liveness.for_worker(worker_key)

    # Issues an RPC and waits for the answer, up to `deadline`. Raises
    # Disconnected (no daemon), Overloaded (backpressure), DeadlineExceeded, or
    # RemoteError carrying the daemon's structured error.
    def call(handler_key, method, params = {}, session: nil, deadline: DEFAULT_RPC_DEADLINE)
      seconds = deadline.to_f
      raise ArgumentError, "deadline must be positive" unless seconds.positive?

      seconds = [ seconds, MAX_RPC_DEADLINE.to_f ].min
      status = liveness
      raise Disconnected, status.message unless status.live?

      payload = (params || {}).deep_stringify_keys
      if JSON.generate(payload).bytesize > MAX_RPC_PARAMS_BYTES
        raise Protocol::Error, "rpc params exceed #{MAX_RPC_PARAMS_BYTES} bytes"
      end
      if RuntimeRelayCall.for_worker(worker_key).open_calls.where(state: "pending").count >= MAX_PENDING_RPCS
        raise Overloaded, "runtime relay for worker #{worker_key} has #{MAX_PENDING_RPCS} calls queued"
      end

      call = RuntimeRelayCall.create!(
        call_id: SecureRandom.uuid, worker_key: worker_key, session_ref: session&.to_s,
        handler_key: handler_key.to_s, method_name: method.to_s, params: payload,
        deadline_at: Time.current + seconds
      )
      Hub.wake(worker_key)
      await(call)
    end

    def subscribe_media(session_ref, capacity: MEDIA_SUBSCRIBER_CAPACITY)
      subscription = MediaBus::Subscription.new(worker_key, session_ref.to_s, capacity: capacity)
      return subscription unless block_given?

      begin
        yield subscription
      ensure
        subscription.close
      end
    end

    def read_bytes(session_ref, cursor: 0, limit: 200)
      ByteChannel.read(worker_key, session_ref.to_s, cursor: cursor, limit: limit)
    end

    private

    def await(call)
      interval = POLL_INTERVAL
      loop do
        call.reload
        return result_of(call) if call.terminal?

        if call.expired_by_deadline?
          # Expire only a still-open row; an answer that raced in wins.
          RuntimeRelayCall.where(id: call.id, state: %w[pending dispatched]).update_all(state: "expired", completed_at: Time.current)
          call.reload
          return result_of(call) if call.state != "expired"

          raise DeadlineExceeded, "runtime relay call #{call.handler_key}.#{call.method_name} exceeded its deadline"
        end

        sleep([ interval, [ call.deadline_at - Time.current, 0.001 ].max ].min)
        interval = [ interval * 1.5, MAX_POLL_INTERVAL ].min
      end
    end

    def result_of(call)
      case call.state
      when "completed" then call.result.is_a?(Hash) && call.result.key?("value") ? call.result["value"] : call.result
      when "expired" then raise DeadlineExceeded, "runtime relay call #{call.handler_key}.#{call.method_name} exceeded its deadline"
      when "cancelled" then raise Disconnected, call.error&.fetch("message", nil) || "runtime relay call was cancelled"
      else
        error = call.error || {}
        raise Disconnected, error["message"] if error["code"] == Disconnected::CODE
        # The daemon and the caller enforce the same deadline; whichever notices
        # first must surface the same error class.
        raise DeadlineExceeded, error["message"] || "runtime relay call exceeded its deadline" if error["code"] == "deadline_exceeded"

        raise RemoteError.new(error["message"] || "relay call failed", code: error["code"] || "remote_error", retryable: !!error["retryable"])
      end
    end
  end
end
