module RuntimeSessions
  module LiveStream
    # Per-process fan-out. One Channel per live session owns the single upstream
    # subscription, a bounded buffer for late joiners and the viewers. Caps are
    # enforced per process (each web process serves its own viewers).
    class Registry
      def initialize
        @mutex = Mutex.new
        @channels = {}
        @total = 0
      end

      def viewer_count(key = nil)
        @mutex.synchronize { key ? @channels[key]&.viewer_count.to_i : @total }
      end

      # Raises CapacityExceeded. The caller must #close the returned Viewer.
      def attach(session_id, source, keepalive: nil)
        key = "#{session_id}/#{source.key}"
        channel = reserve(key, source, keepalive)
        viewer = Viewer.new(channel) { release(key, channel) }
        begin
          channel.add(viewer)
        rescue StandardError
          viewer.close
          raise
        end
        viewer
      end

      private

      def reserve(key, source, keepalive)
        @mutex.synchronize do
          raise CapacityExceeded, :global if @total >= MAX_VIEWERS_TOTAL

          channel = (@channels[key] ||= Channel.new(source, keepalive: keepalive))
          raise CapacityExceeded, :session if channel.viewer_count >= MAX_VIEWERS_PER_SESSION

          @total += 1
          channel.reserve!
          channel
        end
      end

      def release(key, channel)
        stop = @mutex.synchronize do
          @total -= 1
          empty = channel.release! == 0
          @channels.delete(key) if empty && @channels[key].equal?(channel)
          empty
        end
        channel.stop if stop
      end
    end

    class Viewer
      def initialize(channel, &on_close)
        @queue = RuntimeRelay::BoundedQueue.new(VIEWER_QUEUE_CAPACITY)
        @channel = channel
        @on_close = on_close
        @closed = false
        @mutex = Mutex.new
      end

      def push(frame) = @queue.push(frame)
      def next_frame(timeout: nil) = @queue.pop(timeout: timeout)
      def dropped = @queue.dropped

      def close
        first = @mutex.synchronize { !@closed && (@closed = true) }
        return unless first

        @queue.close
        @channel.remove(self)
        @on_close.call
      end
    end

    class Channel
      def initialize(source, keepalive: nil)
        @source = source
        @keepalive = keepalive
        @monitor = Monitor.new
        @viewers = []
        @reserved = 0
        @buffer = []
        @buffer_bytes = 0
        @stopped = false
        @subscription = nil
        @thread = nil
      end

      def viewer_count = @monitor.synchronize { @reserved }
      def reserve! = @monitor.synchronize { @reserved += 1 }
      def release! = @monitor.synchronize { @reserved -= 1 }

      # Registers the viewer and seeds it with the buffered frames (the latest
      # keyframe onward), so a late joiner never starts on a delta frame.
      def add(viewer)
        @monitor.synchronize do
          start_pump
          @buffer.each { |frame| viewer.push(frame) }
          @viewers << viewer
        end
      end

      def remove(viewer) = @monitor.synchronize { @viewers.delete(viewer) }

      def stop
        @monitor.synchronize { @stopped = true }
        @subscription&.close
        @thread&.join(2)
        @keepalive_thread&.join(2)
      end

      private

      def start_pump
        return if @thread

        @subscription = @source.subscribe(capacity: MEDIA_QUEUE)
        @thread = Thread.new { pump }
        @thread.report_on_exception = false
      end

      MEDIA_QUEUE = RuntimeRelay::MEDIA_SUBSCRIBER_CAPACITY

      def pump
        next_keepalive = 0
        loop do
          break if @monitor.synchronize { @stopped }

          next_keepalive = renew(next_keepalive)
          frame = @subscription.next_frame(timeout: TICK)
          publish(frame) if frame
        end
      rescue StandardError => e
        Rails.logger.warn("[RuntimeSessions::LiveStream] pump failed: #{e.class}: #{e.message}")
      end

      # One producer keepalive per interval; a failing provider hook must never
      # take the viewers' pump down with it.
      def renew(due)
        return due unless @keepalive

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return due if now < due

        # Off the pump thread: the hook is an RPC and must not delay frames. At
        # most one runs at a time.
        unless @keepalive_thread&.alive?
          @keepalive_thread = Thread.new do
            @keepalive.call
          rescue StandardError => e
            Rails.logger.warn("[RuntimeSessions::LiveStream] keepalive failed: #{e.class}: #{e.message}")
          end
          @keepalive_thread.report_on_exception = false
        end
        now + KEEPALIVE_INTERVAL
      end

      def publish(frame)
        @monitor.synchronize do
          remember(frame)
          @viewers.each { |viewer| viewer.push(frame) }
        end
      end

      # Bounded, drop-oldest; a keyframe starts a fresh group of pictures.
      def remember(frame)
        if frame["key"]
          @buffer = []
          @buffer_bytes = 0
        end
        @buffer << frame
        @buffer_bytes += frame["data"].to_s.bytesize
        while @buffer.size > BUFFER_FRAMES || (@buffer_bytes > BUFFER_BYTES && @buffer.size > 1)
          @buffer_bytes -= @buffer.shift["data"].to_s.bytesize
        end
      end
    end
  end
end
