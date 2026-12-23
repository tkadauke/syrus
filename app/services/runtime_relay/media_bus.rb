require "json"

module RuntimeRelay
  # Cross-process fan-out of media frames. The hub process that owns the
  # daemon's connection publishes each frame on Action Cable's pub/sub (Solid
  # Cable in production -- the same cross-process transport the app already
  # uses); a subscriber in any process receives it into a bounded
  # drop-oldest queue, so a slow reader sees the newest frames, never a backlog.
  module MediaBus
    module_function

    def stream_name(session_ref) = "runtime_relay:media:#{session_ref}"

    def publish(session_ref, frame)
      ActionCable.server.pubsub.broadcast(stream_name(session_ref), JSON.generate(frame.slice("codec", "ts", "seq", "key", "data")))
    end

    class Subscription
      attr_reader :session_ref

      def initialize(session_ref, capacity: MEDIA_SUBSCRIBER_CAPACITY)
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
        ActionCable.server.pubsub.subscribe(MediaBus.stream_name(session_ref), @callback)
      end

      # Next frame ({"codec","ts","seq","key","data"}) or nil on timeout.
      def next_frame(timeout: nil) = @queue.pop(timeout: timeout)
      def dropped = @queue.dropped

      def close
        ActionCable.server.pubsub.unsubscribe(MediaBus.stream_name(@session_ref), @callback)
        @queue.close
      end
    end
  end
end
