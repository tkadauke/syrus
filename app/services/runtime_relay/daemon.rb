require "ipaddr"
require "monitor"
require "socket"
require "uri"

module RuntimeRelay
  # The per-worker relay daemon. It dials OUT to Syrus, authenticates with the
  # worker's credential, and serves RPCs to whatever handlers plugins have put
  # in HandlerRegistry. It has no provider-specific knowledge.
  #
  # The network is behind a `connector` (callable returning a Transport with
  # `send_text(string)`, `receive(timeout)` -> string | nil (timeout) | :closed,
  # and `close`), so the daemon runs unchanged against the real WebSocket
  # connector or an in-process fake.
  class Daemon
    class AuthenticationFailed < RuntimeRelay::Error
      CODE = "unauthorized".freeze
    end

    class InsecureTransport < RuntimeRelay::Error
      CODE = "insecure_transport".freeze
    end

    # Exponential backoff with jitter, reset after a successful handshake.
    class Backoff
      def initialize(base: 0.5, max: 30.0, jitter: 0.2, random: Random.new)
        @base = base
        @max = max
        @jitter = jitter
        @random = random
        @attempt = 0
      end

      def next_delay
        delay = [ @base * (2**@attempt), @max ].min
        @attempt += 1
        delay + (delay * @jitter * @random.rand)
      end

      def reset = @attempt = 0
    end

    # What a handler sees while serving one request.
    class Context
      attr_reader :session, :deadline_at

      def initialize(daemon, session, deadline_at)
        @daemon = daemon
        @session = session
        @deadline_at = deadline_at
        @cancelled = false
        @emit_lock = Mutex.new
      end

      def cancel! = @emit_lock.synchronize { @cancelled = true }
      def cancelled? = @cancelled

      # Marks this context as owned by the CONNECTION rather than the request:
      # a handler that starts background work (a media stream) calls this so the
      # work is cancelled when the connection drops, even after the request that
      # started it has been answered.
      def detach! = @daemon.detach_context(self)

      # Snapshot of the daemon's media outbox: { queued:, capacity:, dropped: }.
      # Lets a producer shed load before the bounded queue starts dropping.
      def media_pressure = @daemon.media_pressure

      def remaining = [ @deadline_at - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0 ].max

      # Emission is atomic with cancellation: once a context is cancelled
      # (deadline, caller cancel, or disconnect) nothing it emits is queued,
      # so an abandoned handler cannot publish onto a later connection.
      def emit_media(**fields) = @emit_lock.synchronize { @daemon.emit_media(session: session, **fields) unless @cancelled }
      def emit_bytes(data, **fields) = @emit_lock.synchronize { @daemon.emit_bytes(session: session, data: data, **fields) unless @cancelled }
    end

    MEDIA_OUTBOX_CAPACITY = 32
    BYTES_OUTBOX_CAPACITY = 256
    RECEIVE_TICK = 0.05

    attr_reader :worker_key

    def self.loopback?(host)
      return true if host.to_s.casecmp?("localhost")

      IPAddr.new(host.to_s.delete_prefix("[").delete_suffix("]")).loopback?
    rescue IPAddr::InvalidAddressError
      false
    end

    # TLS is mandatory for anything that is not loopback.
    def self.validate_url!(url)
      uri = URI.parse(url.to_s)
      scheme = uri.scheme.to_s.downcase
      raise InsecureTransport, "relay url must be ws(s):// or http(s)://" unless %w[ws wss http https].include?(scheme)
      return uri if %w[wss https].include?(scheme)
      return uri if loopback?(uri.host)

      raise InsecureTransport, "refusing to send the relay credential over #{scheme}:// to #{uri.host}; use wss://"
    rescue URI::InvalidURIError
      raise InsecureTransport, "relay url is not a valid URI"
    end

    def initialize(url:, token:, worker_key:, connector:, capabilities: {}, registry: HandlerRegistry,
                   hostname: Socket.gethostname, sessions: -> { [] }, backoff: Backoff.new,
                   sleeper: ->(seconds) { sleep(seconds) }, ping_interval: 10.0, max_inflight: MAX_INFLIGHT_RPCS,
                   logger: Rails.logger)
      @url = self.class.validate_url!(url).to_s
      @token = token
      @worker_key = worker_key
      @connector = connector
      @capabilities = capabilities
      @registry = registry
      @hostname = hostname
      @sessions = sessions
      @backoff = backoff
      @sleeper = sleeper
      @ping_interval = ping_interval
      @max_inflight = max_inflight
      @logger = logger
      @stop = false
      @write_lock = Mutex.new
      @inflight = {}
      @detached = []
      @workers = []
      @inflight_lock = Mutex.new
      @media_outbox = BoundedQueue.new(MEDIA_OUTBOX_CAPACITY)
      @bytes_outbox = BoundedQueue.new(BYTES_OUTBOX_CAPACITY)
      @media_seq = Hash.new(-1)
      @media_lock = Mutex.new
    end

    def stop = @stop = true
    def stopped? = @stop

    # Connects, serves, and reconnects with backoff until stopped. Returns
    # normally on stop; raises AuthenticationFailed (never retried: the
    # operator must issue a new credential).
    def run
      until @stop
        begin
          serve_once
        rescue AuthenticationFailed, InsecureTransport
          raise
        rescue StandardError => e
          @logger.warn("[RuntimeRelay::Daemon] connection ended: #{e.class}: #{e.message}")
        end
        break if @stop

        @sleeper.call(@backoff.next_delay)
      end
    end

    # One connection lifetime. Returns when the transport closes.
    def serve_once
      @transport = @connector.call(@url, @token)
      @last_heard = now
      handshake
      @backoff.reset
      loop_frames
    ensure
      cancel_inflight
      @transport&.close
      @transport = nil
    end

    def emit_media(session:, codec:, ts:, key:, data:, seq: nil)
      encoded = Base64.strict_encode64(data)
      # Sequence allocation and enqueue are one critical section so concurrent
      # emitters cannot duplicate or reorder per-session sequence numbers.
      @media_lock.synchronize do
        seq ||= (@media_seq[session] += 1)
        @media_outbox.push(Protocol.encode(:media, :frame, session: session, codec: codec, ts: ts, seq: seq,
          key: key ? true : false, data: encoded))
      end
    end

    def emit_bytes(session:, data:, stream: "log", encoding: "text")
      data = Base64.strict_encode64(data) if encoding.to_s == "base64" && !data.empty? && data.encoding == Encoding::BINARY
      @bytes_outbox.push(Protocol.encode(:bytes, :chunk, session: session, stream: stream, encoding: encoding, data: data))
    end

    def media_dropped = @media_outbox.dropped

    def media_pressure = { queued: @media_outbox.size, capacity: MEDIA_OUTBOX_CAPACITY, dropped: @media_outbox.dropped }

    def detach_context(context) = @inflight_lock.synchronize { @detached << context }

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def handshake
      write(Protocol.encode(:ctl, :hello, worker_key: @worker_key, protocol: PROTOCOL_VERSION, hostname: @hostname,
        capabilities: @capabilities, handlers: @registry.keys, sessions: Array(@sessions.call)))
      deadline = now + 15
      loop do
        raise Error, "relay handshake timed out" if now > deadline

        raw = @transport.receive(RECEIVE_TICK)
        raise Error, "relay closed during handshake" if raw == :closed
        next if raw.nil?

        frame = Protocol.decode(raw)
        if frame["ch"] == "ctl" && frame["t"] == "error"
          raise AuthenticationFailed, frame["message"] if frame["code"] == "unauthorized"

          raise Error, "relay rejected hello: #{frame['code']}: #{frame['message']}"
        end
        return if frame["ch"] == "ctl" && frame["t"] == "welcome"

        raise Protocol::Error, "expected welcome, got #{frame['ch']}/#{frame['t']}"
      end
    end

    def loop_frames
      last_ping = now
      until @stop
        raw = @transport.receive(RECEIVE_TICK)
        return if raw == :closed

        if raw
          @last_heard = now
          handle(Protocol.decode(raw))
        end
        flush_outboxes
        if now - last_ping >= @ping_interval
          write(Protocol.encode(:ctl, :ping))
          last_ping = now
        end
        raise Error, "relay heartbeat lost" if now - @last_heard > @ping_interval * 3
      end
    end

    def handle(frame)
      case [ frame["ch"], frame["t"] ]
      in [ "ctl", "ping" ] then write(Protocol.encode(:ctl, :pong))
      in [ "ctl", "pong" ] then nil
      in [ "ctl", "error" ]
        raise AuthenticationFailed, frame["message"] if frame["code"] == "unauthorized"

        raise Error, "relay error #{frame['code']}: #{frame['message']}"
      in [ "ctl", "bye" ] then raise Error, "relay said goodbye"
      in [ "rpc", "request" ] then serve_request(frame)
      in [ "rpc", "cancel" ] then @inflight_lock.synchronize { @inflight[frame["id"]]&.cancel! }
      else nil
      end
    end

    def serve_request(frame)
      id = frame["id"]
      duplicate = false
      admitted = @inflight_lock.synchronize do
        if @inflight.key?(id)
          duplicate = true
          next false
        end
        next false if @inflight.size >= @max_inflight

        @inflight[id] = Context.new(self, frame["session"], now + (frame["deadline_ms"] / 1000.0))
        true
      end
      return if duplicate
      return respond_error(id, "overloaded", "daemon has #{@max_inflight} requests in flight", retryable: true) unless admitted

      context = @inflight_lock.synchronize { @inflight[id] }
      Thread.new do
        Thread.current.report_on_exception = false
        run_handler(frame, context)
      end
    end

    def run_handler(frame, context)
      id = frame["id"]
      handler = @registry.fetch(frame["handler"])
      return respond_error(id, "unknown_handler", "no handler registered for #{frame['handler']}") unless handler

      outcome = call_with_deadline(handler, frame, context)
      return if outcome == :cancelled
      return if outcome == :deadline && respond_deadline(id, context)

      respond_ok(id, outcome) unless context.cancelled?
    rescue RuntimeRelay::RemoteError => e
      respond_error(id, e.code, e.message, retryable: e.retryable) unless context.cancelled?
    rescue StandardError => e
      respond_error(id, "handler_error", CommandRedactor.redact("#{e.class}: #{e.message}").truncate(1000)) unless context.cancelled?
    ensure
      # Only release our own entry: a reconnected daemon may have admitted a
      # new request under the same id.
      @inflight_lock.synchronize { @inflight.delete(id) if @inflight[id].equal?(context) }
    end

    # Deadlines are cooperative: the handler runs on its own thread and is
    # never interrupted mid-call (no Timeout.timeout injecting an exception
    # into plugin code holding a DB connection or mutex). When the deadline
    # passes the context is cancelled so the handler can stop, the caller gets
    # deadline_exceeded, and the handler's late result is discarded.
    def call_with_deadline(handler, frame, context)
      worker = Thread.new do
        Thread.current.report_on_exception = false
        handler.call(frame["method"], frame.fetch("params", {}), context)
      end
      @inflight_lock.synchronize { @workers << worker }
      begin
        # Poll in slices so connection cancellation releases this thread (and
        # its in-flight slot) even when the handler ignores context.cancelled?.
        until context.remaining <= 0
          return :cancelled if context.cancelled?
          return worker.value if worker.join([ context.remaining, DEADLINE_POLL ].min)
        end
        return worker.value unless worker.alive?

        context.cancel!
        :deadline
      ensure
        @inflight_lock.synchronize { @workers.delete(worker) } unless worker.alive?
      end
    end

    def respond_deadline(id, _context)
      respond_error(id, "deadline_exceeded", "handler exceeded its deadline", retryable: true)
      true
    end

    def respond_ok(id, result)
      write(Protocol.encode(:rpc, :response, id: id, ok: true, result: result))
    rescue Protocol::Error, JSON::GeneratorError => e
      respond_error(id, "result_too_large", e.message)
    end

    def respond_error(id, code, message, retryable: false)
      write(Protocol.encode(:rpc, :response, id: id, ok: false, error: { code: code, message: message.to_s.truncate(4000), retryable: retryable }))
    end

    def flush_outboxes
      8.times do
        frame = @bytes_outbox.pop(timeout: 0) || @media_outbox.pop(timeout: 0)
        break unless frame

        write(frame)
      end
    end

    def write(json)
      @write_lock.synchronize { @transport&.send_text(json) }
    end

    HANDLER_GRACE = 2.0
    DEADLINE_POLL = 0.02

    # Cancels in-flight work and waits (bounded) for handler threads so none
    # survives into the next connection. A handler that ignores cancellation
    # past the grace period is abandoned to finish on its own; its response
    # writes go to the then-current transport only if it still matches.
    def cancel_inflight
      workers = @inflight_lock.synchronize do
        @inflight.each_value(&:cancel!)
        @detached.each(&:cancel!)
        @detached.clear
        @inflight.clear # release the slots; stale handlers can no longer write
        @workers.dup
      end
      deadline = now + HANDLER_GRACE
      workers.each { |worker| worker.join([ deadline - now, 0 ].max) }
      @inflight_lock.synchronize { @workers.reject! { |w| !w.alive? } }
      # Every context is cancelled by now, so nothing new can be queued;
      # discard output that belonged to the dead connection.
      [ @bytes_outbox, @media_outbox ].each { |queue| nil while queue.pop(timeout: 0) }
    end
  end
end
