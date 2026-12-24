require "base64"

module RuntimeSessions
  # Live media for the Runtime panel: turns a relay media channel (see
  # RuntimeRelay::MediaBus) into an HTTP response a browser can show.
  #
  # Pieces:
  #   * Source    -- where a session's frames come from (RelaySource by default).
  #   * Codecs    -- picks the HTTP representation from the codec metadata the
  #                  media channel carries (Codecs::Mjpeg today; see Codecs for
  #                  how an H.264 delivery is added without a protocol change).
  #   * Registry  -- per-process fan-out: one shared upstream subscription and a
  #                  bounded drop-oldest buffer per session, one bounded queue
  #                  per viewer, hard per-session and global viewer caps.
  #   * Body      -- the Rack body the controller streams.
  #
  # Frames live in memory only. Nothing here touches the relay protocol.
  module LiveStream
    # Capability value (`capabilities["stream"]`) a provider declares to say its
    # media channel can be streamed. Each codec in Codecs lists the stream kinds
    # it serves.
    class CapacityExceeded < StandardError
      attr_reader :scope

      def initialize(scope)
        @scope = scope
        super("runtime stream viewer limit reached (#{scope})")
      end
    end

    MAX_VIEWERS_PER_SESSION = 4
    MAX_VIEWERS_TOTAL = 32
    VIEWER_QUEUE_CAPACITY = 8
    BUFFER_FRAMES = 8
    BUFFER_BYTES = 8 * 1024 * 1024
    FIRST_FRAME_TIMEOUT = 12 # seconds a new viewer waits for the first frame (a lazy producer must start)
    IDLE_TIMEOUT = 30 # seconds without a frame before the stream ends
    MAX_DURATION = 30 * 60 # seconds; the panel's <img> reconnects if it wants more
    TICK = 1 # seconds between session-state checks while waiting for frames
    # While a session has viewers its provider is told so (Provider#stream_keepalive)
    # at this cadence; a lazily started media producer lapses without it.
    KEEPALIVE_INTERVAL = 8

    class << self
      # Test/plugin seam: ->(runtime_session) { source or nil }.
      attr_writer :source_resolver

      # `connected_workers` (optional) is a precomputed {worker_key => bool}
      # from #connected_workers_for, so a list of sessions needs one query.
      def source_for(session, connected_workers: nil)
        return nil unless session.active?

        resolver = @source_resolver || method(:relay_source_for)
        source = resolver.call(session)
        return nil unless source

        live = if connected_workers && source.respond_to?(:worker_key)
          connected_workers.fetch(source.worker_key, false)
        else
          source.live?
        end
        source if live
      end

      # One query for the relay connectedness of every stream-capable session.
      def connected_workers_for(sessions)
        keys = sessions.select { |s| s.relay_worker_key && Codecs.stream_kind?(s.capabilities["stream"]) }
                       .map(&:relay_worker_key).uniq
        return {} if keys.empty?

        daemons = RuntimeRelayDaemon.where(worker_key: keys).index_by(&:worker_key)
        keys.index_with { |key| !!daemons[key]&.connected? }
      end

      # Present only while a live media source is attached.
      def url_for(session, connected_workers: nil)
        return nil unless session.chat_session_id && source_for(session, connected_workers: connected_workers)

        "/api/v1/app/chats/#{session.chat_session_id}/runtime_sessions/#{session.id}/stream"
      end

      # ->() asking the session's provider to start/renew its media producer, or
      # nil when the provider has no such hook. Runs on the channel's pump
      # thread, so it checks out its own database connection.
      def keepalive_for(session_id)
        session = RuntimeSession.find_by(id: session_id)
        provider_class = session && RuntimeSessionProviders.for(session.provider_key)
        return nil unless provider_class&.method_defined?(:stream_keepalive) &&
          provider_class.instance_method(:stream_keepalive).owner != Syrus::Plugin::RuntimeSessionProvider

        lambda do
          ActiveRecord::Base.connection_pool.with_connection { provider_class.new.stream_keepalive(session_id) }
        end
      rescue StandardError => e
        Rails.logger.warn("[RuntimeSessions::LiveStream] keepalive lookup failed: #{e.class}: #{e.message}")
        nil
      end

      def registry = (@registry ||= Registry.new)
      def reset!
        @registry = nil
        @source_resolver = nil
      end

      private

      def relay_source_for(session)
        worker_key = session.relay_worker_key
        return nil unless worker_key && Codecs.stream_kind?(session.capabilities["stream"])

        RelaySource.new(worker_key, session.id.to_s)
      end
    end

    # Frames of one session from the relay's media channel.
    class RelaySource
      attr_reader :key, :worker_key

      def initialize(worker_key, session_ref)
        @worker_key = worker_key
        @session_ref = session_ref
        @key = [ worker_key, session_ref ].join(":")
      end

      def live? = RuntimeRelay::WorkerRelay.new(@worker_key).connected?

      # => object responding to #next_frame(timeout:) and #close
      def subscribe(capacity:)
        RuntimeRelay::WorkerRelay.new(@worker_key).subscribe_media(@session_ref, capacity: capacity)
      end
    end
  end
end
