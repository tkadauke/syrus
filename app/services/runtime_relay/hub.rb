require "socket"

module RuntimeRelay
  # Server side of the relay. `Hub::Link` is the state for ONE daemon
  # connection and lives in the web process that accepted the WebSocket; it is
  # transport-agnostic (it is handed a `transmit` callable), which is also what
  # lets the specs drive it with an in-process fake daemon.
  #
  # Other processes never touch a Link. They insert RuntimeRelayCall rows and
  # wake the owner (Hub.wake, a Solid Cable broadcast); the owning Link claims
  # pending rows, forwards them to the daemon, and writes the answers back.
  module Hub
    HEARTBEAT_INTERVAL = 10 # seconds, advertised to the daemon in `welcome`

    module_function

    def wake_stream(worker_key) = "runtime_relay:worker:#{worker_key}"

    def wake(worker_key)
      ActionCable.server.pubsub.broadcast(wake_stream(worker_key), "wake")
    rescue StandardError => e
      # The Link also pumps on a timer, so a lost wake only costs latency.
      Rails.logger.warn("[RuntimeRelay] wake failed: #{e.class}: #{e.message}")
    end

    class Link
      attr_reader :worker_key, :connection_id

      # authorized_key: the worker the credential was minted for.
      # transmit:       ->(json_string) delivering a frame to the daemon.
      # closer:         ->(reason) closing the underlying transport.
      def initialize(authorized_key:, transmit:, closer: ->(_reason) { }, hub_host: Socket.gethostname)
        @authorized_key = authorized_key.to_s
        @transmit = transmit
        @closer = closer
        @hub_host = hub_host
        @state = :awaiting_hello
        @mutex = Monitor.new
        @cancelled_sent = {}
      end

      def ready? = @state == :ready
      def closed? = @state == :closed

      # Handles one raw frame from the daemon. Malformed frames close the link
      # with a protocol error rather than being guessed at.
      def receive(raw)
        @mutex.synchronize do
          return if closed?

          frame = Protocol.decode(raw)
          if @state == :awaiting_hello
            frame["ch"] == "ctl" && frame["t"] == "hello" ? handle_hello(frame) : fail_link("protocol_error", "expected hello")
          else
            handle_if_current(frame)
          end
        end
      rescue Protocol::Error => e
        fail_link(e.code, e.message)
      end

      # Called from the channel's timer and from wake-ups.
      def pump
        @mutex.synchronize do
          return unless ready?
          return superseded! unless owns_connection?

          RuntimeRelayDaemon.where(worker_key: worker_key, connection_id: connection_id).update_all(last_seen_at: Time.current)
          expire_calls
          dispatch_pending
          send_ctl("ping") if due_for_ping?
        end
      rescue StandardError => e
        Rails.logger.error("[RuntimeRelay] pump failed for #{worker_key}: #{e.class}: #{e.message}")
      end

      # The transport went away (or the link is being torn down).
      def disconnected!
        @mutex.synchronize do
          return if closed?

          @state = :closed
          return unless worker_key

          RuntimeRelayDaemon.where(worker_key: worker_key, connection_id: connection_id)
            .update_all(disconnected_at: Time.current, connection_id: nil)
          fail_dispatched_calls("daemon disconnected before answering")
        end
      end

      private

      def handle_hello(frame)
        claimed = frame["worker_key"]
        unless Credential.matches_worker?(@authorized_key, claimed)
          return fail_link("unauthorized", "credential is not valid for worker #{claimed}")
        end

        @worker_key = @authorized_key
        @connection_id = SecureRandom.uuid
        now = Time.current
        previous_connection_id = nil
        RuntimeRelayDaemon.transaction do
          daemon = RuntimeRelayDaemon.find_or_initialize_by(worker_key: worker_key)
          daemon.lock! if daemon.persisted?
          return fail_link("unauthorized", "relay credential has been revoked") if daemon.revoked?

          # Hold the daemon row through the ownership change so revocation
          # cannot commit between its check and this write.
          previous_connection_id = daemon.connection_id if daemon.persisted?
          daemon.update!(
            connection_id: connection_id, hub_host: @hub_host, hostname: frame["hostname"],
            protocol_version: frame.fetch("protocol", PROTOCOL_VERSION), capabilities: frame.fetch("capabilities", {}),
            handlers: frame.fetch("handlers", []), sessions: frame.fetch("sessions", []),
            connected_at: now, last_seen_at: now, disconnected_at: nil
          )
        end
        if previous_connection_id.present?
          fail_dispatched_calls("daemon reconnected before answering", failed_connection_id: previous_connection_id)
        end
        @last_ping_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @state = :ready
        send_ctl("welcome", connection_id: connection_id, heartbeat_interval: HEARTBEAT_INTERVAL,
          max_inflight: MAX_INFLIGHT_RPCS, protocol: PROTOCOL_VERSION)
        dispatch_pending
      end

      def handle(frame)
        touch
        case [ frame["ch"], frame["t"] ]
        in [ "ctl", "ping" ] then send_ctl("pong")
        in [ "ctl", "pong" ] then nil
        in [ "ctl", "sessions" ]
          RuntimeRelayDaemon.where(worker_key: worker_key).update_all(sessions: frame["sessions"])
        in [ "ctl", "bye" ] then disconnected!
        in [ "rpc", "response" ] then complete_call(frame)
        in [ "media", "frame" ]
          MediaBus.publish(worker_key, frame["session"], frame) if session_owned?(frame["session"])
        in [ "bytes", "chunk" ]
          return unless session_owned?(frame["session"])

          ByteChannel.append(worker_key, frame["session"], frame["data"], stream: frame.fetch("stream", "log"), encoding: frame.fetch("encoding", "text"))
        else
          fail_link("protocol_error", "unexpected #{frame['ch']}/#{frame['t']} from daemon")
        end
      end

      # Serialize acceptance of daemon output with revocation. If revocation
      # commits first, this Link closes without acting on the frame. If this
      # lock is acquired first, revocation cannot commit until handling ends.
      def handle_if_current(frame)
        RuntimeRelayDaemon.transaction do
          daemon = RuntimeRelayDaemon.lock.find_by(worker_key: worker_key)
          return superseded! unless daemon&.connection_id == connection_id && !daemon.revoked?

          handle(frame)
        end
      end

      # A daemon may only emit media/bytes for sessions the server bound to
      # its worker: a RuntimeSession assigned to this worker (session ref is
      # the RuntimeSession id), or a session the server itself addressed to
      # this worker in an RPC. A session owned by a different worker is never
      # accepted. The daemon's self-reported session list is not consulted.
      def session_owned?(session_ref)
        ref = session_ref.to_s
        if ref.match?(/\A\d+\z/) && (record = RuntimeSession.select(:id, :metadata).find_by(id: ref))
          return record.relay_worker_key == worker_key
        end

        RuntimeRelayCall.where(worker_key: worker_key, session_ref: ref).exists?
      end

      def complete_call(frame)
        return unless connection_scoping_available?

        call = RuntimeRelayCall.find_by(call_id: frame["id"], worker_key: worker_key)
        return unless call # unknown or someone else's id: ignore, never act on it

        attrs = if frame["ok"]
          { state: "completed", result: { "value" => frame["result"] } }
        else
          { state: "failed", error: frame["error"].slice("code", "message", "retryable") }
        end
        RuntimeRelayCall.where(id: call.id, state: "dispatched", connection_id: connection_id)
          .update_all(attrs.merge(completed_at: Time.current, updated_at: Time.current))
      end

      def dispatch_pending
        return unless connection_scoping_available?

        RuntimeRelayDaemon.transaction do
          # Serialize dispatch with connection replacement across hub processes.
          # Keeping this row lock through send_frame means a replacement cannot
          # become owner between the call claim and delivery to this connection.
          daemon = RuntimeRelayDaemon.lock.find_by(worker_key: worker_key)
          return unless daemon&.connection_id == connection_id && !daemon.revoked?

          window = MAX_INFLIGHT_RPCS - RuntimeRelayCall.for_worker(worker_key).where(state: "dispatched").count
          return if window <= 0

          RuntimeRelayCall.for_worker(worker_key).where(state: "pending").order(:id).limit(window).each do |call|
            remaining_ms = ((call.deadline_at - Time.current) * 1000).to_i
            next if remaining_ms <= 0 # expire_calls settles it

            claimed = RuntimeRelayCall.where(id: call.id, state: "pending").update_all(
              state: "dispatched", connection_id: connection_id, dispatched_at: Time.current
            )
            next unless claimed == 1

            send_frame(Protocol.encode(:rpc, :request, id: call.call_id, handler: call.handler_key, method: call.method_name,
              params: call.params || {}, session: call.session_ref, deadline_ms: [ remaining_ms, 1 ].max))
          end
        end
      end

      def expire_calls
        scope = RuntimeRelayCall.for_worker(worker_key).open_calls.where("deadline_at <= ?", Time.current)
        scope.to_a.each do |call|
          next unless RuntimeRelayCall.where(id: call.id, state: %w[pending dispatched]).update_all(state: "expired", completed_at: Time.current) == 1

          send_ctl_rpc_cancel(call.call_id) if call.state == "dispatched"
        end
      end

      def send_ctl_rpc_cancel(call_id)
        send_frame(Protocol.encode(:rpc, :cancel, id: call_id))
      end

      def fail_dispatched_calls(message, failed_connection_id: connection_id)
        return unless connection_scoping_available?

        RuntimeRelayCall.for_worker(worker_key).where(state: "dispatched", connection_id: failed_connection_id).update_all(
          state: "failed", error: { "code" => Disconnected::CODE, "message" => message }, completed_at: Time.current
        )
      end

      def owns_connection?
        RuntimeRelayDaemon.where(worker_key: worker_key, connection_id: connection_id, revoked_at: nil).exists?
      end

      # A process that booted against the pre-expand schema keeps that column
      # snapshot for its lifetime. Leave calls pending for deadline handling
      # rather than dispatching without the ownership fence.
      def connection_scoping_available?
        RuntimeRelayCall.column_names.include?("connection_id")
      end

      def superseded!
        @state = :closed
        @closer.call("superseded")
      end

      def touch
        RuntimeRelayDaemon.where(worker_key: worker_key, connection_id: connection_id).update_all(last_seen_at: Time.current)
      end

      def due_for_ping?
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return false if now - @last_ping_at < HEARTBEAT_INTERVAL

        @last_ping_at = now
        true
      end

      def send_ctl(type, **fields) = send_frame(Protocol.encode(:ctl, type, **fields))
      def send_frame(json) = @transmit.call(json)

      def fail_link(code, message)
        begin
          send_frame(Protocol.encode(:ctl, :error, code: code, message: message.to_s.truncate(500)))
        rescue StandardError
          nil
        end
        disconnected! if worker_key
        @state = :closed
        @closer.call(code)
      end
    end
  end
end
