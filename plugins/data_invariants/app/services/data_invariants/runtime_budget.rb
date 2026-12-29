module DataInvariants
  # Count physical reads independently of logical candidate progress. A probe,
  # a lookahead row and a failed page all consume capacity.
  class RuntimeBudget
    class Exhausted < Database::Rejected; end
    class Pressure < Database::Rejected; end

    MAX_DEFERRALS = 3
    POLL_INTERVAL = 0.25
    DEFAULTS = {
      "query_ms" => 60_000, "query_rows" => 10_001, "query_bytes" => 20.megabytes,
      "check_ms" => 600_000, "statements" => 10_010, "pages" => 10_000,
      "rows" => 21_000, "bytes" => 64.megabytes, "connections" => MAX_DEFERRALS + 1,
      "starts_per_minute" => 60, "jitter_seconds" => 30, "max_lag_seconds" => nil
    }.freeze

    attr_reader :usage

    def initialize(target, check = nil, &check_cancelled)
      @check_cancelled = check_cancelled
      @limits = target.limits
      @check = check
      @attempt = check&.started_at
      @next_poll = 0
      @usage = (check&.runtime_usage || {}).dup
      @deadline = now + @limits.fetch("check_ms") / 1000.0
      if check&.first_started_at
        @deadline -= [ Time.current - check.first_started_at, 0 ].max
      end
    end

    def connect!
      guard!
      charge!("connections")
      save!
    end

    def timeout(ms)
      remaining = ((@deadline - now) * 1000).ceil
      raise Exhausted if remaining <= 0
      [ ms, @limits.fetch("query_ms"), remaining ].min
    end

    def query(ms, page: false)
      guard!
      raise Exhausted if page && usage.fetch("pages", 0) >= @limits.fetch("pages")
      charge!("statements")
      charge!("pages") if page
      save!
      duration = timeout(ms)
      @query_rows = @query_bytes = 0
      started = now
      @query_deadline = started + duration / 1000.0
      result = yield duration
      guard!
      result
    ensure
      if started
        @usage["query_ms"] = @usage.fetch("query_ms", 0) + ((now - started) * 1000).round(3)
        @query_deadline = nil
      end
    end

    # Session commands also need a deadline when no read is in progress.
    def io_deadline(ms)
      [ @deadline, @query_deadline, now + ms / 1000.0 ].compact.min
    end

    def wait_for_io(deadline)
      guard!(poll: false)
      remaining = deadline - now
      raise Exhausted if remaining <= 0

      ready = yield [ remaining, POLL_INTERVAL ].min
      raise Exhausted if now >= deadline

      @check_cancelled&.call unless ready
      ready
    end

    def row!(row)
      guard!(poll: false)
      remaining = [ @limits.fetch("query_bytes") - @query_bytes, @limits.fetch("bytes") - usage.fetch("bytes", 0) ].min
      raise Exhausted if row.values.any? { |value| String === value && value.bytesize > remaining }

      bytes = row.to_json.bytesize
      charge!("rows")
      charge!("bytes", bytes)
      @query_rows += 1
      @query_bytes += bytes
      raise Exhausted if @query_rows > @limits.fetch("query_rows") || @query_bytes > @limits.fetch("query_bytes")
    end

    def guard!(poll: true)
      time = now
      raise Exhausted if time >= @deadline || (@query_deadline && time >= @query_deadline)
      return unless @check && (poll || time >= @next_poll)

      # Do not reload the record here. Resolution can have pending changes
      # inside the final transaction, and a stale worker must keep its fence.
      @next_poll = time + POLL_INTERVAL
      raise Database::Rejected unless Check.uncached { running.exists? }
    end

    def save!
      return unless @check

      updated = running.update_all(runtime_usage: usage, updated_at: Time.current)
      raise Database::Rejected unless updated == 1
    end

    private

    def running
      Check.where(id: @check.id, state: "running", started_at: @attempt)
    end

    def charge!(key, amount = 1)
      value = usage.fetch(key, 0) + amount
      raise Exhausted if value > @limits.fetch(key)
      usage[key] = value
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
