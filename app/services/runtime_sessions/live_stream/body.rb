module RuntimeSessions
  module LiveStream
    # Rack response body for one viewer. `each` yields encoded chunks until the
    # session stops, the source goes quiet, the max duration passes, or the
    # client goes away (the write raises); `close` always releases the viewer.
    class Body
      def initialize(runtime_session_id:, viewer:, codec:, first_frame:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @id = runtime_session_id
        @viewer = viewer
        @codec = codec
        @first = first_frame
        @clock = clock
      end

      def each
        started = last_frame_at = last_check = @clock.call
        frame = @first
        loop do
          if frame
            chunk = @codec.accepts?(frame["codec"]) ? @codec.encode(frame) : nil
            yield chunk if chunk
            last_frame_at = @clock.call
          end
          now = @clock.call
          break if now - started > MAX_DURATION || now - last_frame_at > IDLE_TIMEOUT

          frame = @viewer.next_frame(timeout: TICK)
          if frame.nil? || now - last_check >= TICK
            last_check = now
            break unless session_active?
          end
        end
      ensure
        close
      end

      def close = @viewer.close

      private

      def session_active?
        # Scoped checkout: the stream outlives the request, so a plain query
        # would pin a pooled connection to this thread for the whole stream.
        ActiveRecord::Base.connection_pool.with_connection do
          state = RuntimeSession.where(id: @id).pick(:state)
          state.present? && !%w[failed stopped].include?(state)
        end
      end
    end
  end
end
