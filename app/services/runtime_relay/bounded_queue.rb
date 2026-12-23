module RuntimeRelay
  # Thread-safe FIFO with a hard capacity. A full queue drops its OLDEST entry
  # (media wants the newest frame, never a growing backlog) and counts what it
  # dropped so a slow consumer is observable rather than silent.
  class BoundedQueue
    attr_reader :capacity

    def initialize(capacity)
      raise ArgumentError, "capacity must be positive" unless capacity.is_a?(Integer) && capacity.positive?

      @capacity = capacity
      @items = []
      @dropped = 0
      @closed = false
      @mutex = Mutex.new
      @cond = ConditionVariable.new
    end

    # Returns how many entries were dropped to make room (0 or 1).
    def push(item)
      @mutex.synchronize do
        return 0 if @closed

        dropped = 0
        while @items.size >= @capacity
          @items.shift
          dropped += 1
        end
        @dropped += dropped
        @items << item
        @cond.signal
        dropped
      end
    end

    # Next item, or nil on timeout / once closed and drained.
    def pop(timeout: nil)
      deadline = timeout && Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      @mutex.synchronize do
        loop do
          return @items.shift unless @items.empty?
          return nil if @closed

          remaining = deadline && deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          return nil if remaining && remaining <= 0

          @cond.wait(@mutex, remaining)
        end
      end
    end

    def size = @mutex.synchronize { @items.size }
    def dropped = @mutex.synchronize { @dropped }
    def closed? = @mutex.synchronize { @closed }

    def close
      @mutex.synchronize do
        @closed = true
        @cond.broadcast
      end
    end
  end
end
