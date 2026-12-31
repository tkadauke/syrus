require "json"

module RuntimeRelay
  # Cross-process fan-out of media frames. The hub process that owns the
  # daemon's connection publishes each frame on Action Cable's pub/sub (Solid
  # Cable in production -- the same cross-process transport the app already
  # uses); a subscriber in any process receives it into a bounded
  # drop-oldest queue, so a slow reader sees the newest frames, never a backlog.
  module MediaBus
    module_function

    # Namespaced by worker so two workers using the same opaque session
    # reference never share a stream.
    def self.stream_name(worker_key, session_ref)
      "runtime_relay:media:#{worker_key}:#{session_ref}"
    end

    def publish(worker_key, session_ref, frame)
      ActionCable.server.pubsub.broadcast(MediaBus.stream_name(worker_key, session_ref), JSON.generate(frame.slice("codec", "ts", "seq", "key", "data")))
    end

    # How long subscribing waits for the pub/sub adapter to confirm. Solid
    # Cable confirms before `subscribe` returns; the async adapter registers
    # the subscriber from its event loop a moment later, and drops a frame
    # broadcast before then.
    SUBSCRIBE_CONFIRMATION_TIMEOUT = 2

    class Subscription
      attr_reader :worker_key, :session_ref

      def initialize(worker_key, session_ref, capacity: MEDIA_SUBSCRIBER_CAPACITY)
        @worker_key = worker_key
        @session_ref = session_ref
        @queue = BoundedQueue.new(capacity)
        @callback = lambda do |message|
          frame = begin
            JSON.parse(message)
          rescue JSON::ParserError
            nil
          end
          @queue.push(frame) if frame.is_a?(Hash)
        end
        # Return once frames published from here on reach this subscription.
        confirmed = Thread::Queue.new
        ActionCable.server.pubsub.subscribe(MediaBus.stream_name(worker_key, session_ref), @callback, -> { confirmed << true })
        confirmed.pop(timeout: SUBSCRIBE_CONFIRMATION_TIMEOUT)
      end

      # Next frame ({"codec","ts","seq","key","data"}) or nil on timeout.
      def next_frame(timeout: nil) = @queue.pop(timeout: timeout)
      def dropped = @queue.dropped

      def close
        ActionCable.server.pubsub.unsubscribe(MediaBus.stream_name(@worker_key, @session_ref), @callback)
        @queue.close
      end
    end
  end
end
