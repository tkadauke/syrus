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
    FIRST_FRAME_TIMEOUT = 5 # seconds a new viewer waits for the first frame
    IDLE_TIMEOUT = 30 # seconds without a frame before the stream ends
    MAX_DURATION = 30 * 60 # seconds; the panel's <img> reconnects if it wants more
    TICK = 1 # seconds between session-state checks while waiting for frames

    class << self
      # Test/plugin seam: ->(runtime_session) { source or nil }.
      attr_writer :source_resolver

      def source_for(session)
        return nil unless session.active?

        resolver = @source_resolver || method(:relay_source_for)
        source = resolver.call(session)
        source if source&.live?
      end

      # Present only while a live media source is attached.
      def url_for(session)
        return nil unless session.chat_session_id && source_for(session)

        "/api/v1/app/chats/#{session.chat_session_id}/runtime_sessions/#{session.id}/stream"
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
      attr_reader :key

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
