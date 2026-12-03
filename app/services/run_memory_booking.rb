require "monitor"

# Memory a worker has promised to Runs it admitted but whose use the measured
# working set does not show yet -- the memory counterpart of the in-flight CPU
# booking in GraderResourceGrant.
#
# RunHostAdmission compares the pod's limit with its measured working set. That
# snapshot is right about the past and blind to the next few minutes: three
# e2e shards, an RSpec shard and two agent turns claimed within seconds of each
# other all see the same nearly empty pod, all start, and minutes later grow
# into one OOM kill that takes every Run on the worker with it. Spawned
# processes cannot be confined per Run on a pod without cgroup delegation, so
# nothing else stops that.
#
# A booking is a Run's reservation minus what it has already been seen using:
#
#   * a grader books its declared `resources.memory`; an undeclared grader books
#     one PARALLEL_PROCESS_MEMORY_BYTES per core it is booked for (one for a
#     serial grader, half the host for `cpu: all`);
#   * an agent turn books a fixed reserve (agent_reserve_bytes) for what its
#     tool calls -- test suites, builds, dev servers -- may start;
#   * everything else books nothing and is left to the measured floor.
#
# Once a Run's spawned processes report their peak RSS the working set already
# carries that much of it, so only the remainder stays booked; a Run that has
# grown to its reservation books nothing more. That keeps the booking from
# counting the same bytes twice, the over-reservation that once kept workers
# at a fraction of their memory refusing work.
#
# Where the bookings come from, so none can leak:
#
#   * Runs that visibly occupy the host -- an unfinished spawned process here,
#     or a fresh heartbeat in a workspace homed here (RunHostAdmission's own
#     liveness rule) -- are read from the database each time, across every
#     process on the host. A Run that finishes, or whose worker died, stops
#     matching and its booking is gone.
#   * A Run admitted moments ago may match neither yet: a distributed grader
#     checks out and prepares for minutes before it spawns. Those are held in a
#     process-local registry from admission until RunJob finishes the Run,
#     self-pruned once the Run is terminal, and lost with the process -- which
#     takes the Run's processes with it.
class RunMemoryBooking
  Reservation = Data.define(:bytes, :source)

  # What an agent turn may grow into on a worker whose spawned processes run
  # unconfined: the agent CLI itself plus the test suite or build it starts.
  DEFAULT_AGENT_RESERVE_BYTES = 1536 * 1024**2
  # With delegated cgroups every spawned process runs under a per-Run memory
  # limit, so an agent turn that overshoots is killed alone rather than taking
  # the pod down; half the reserve is enough to keep the pod out of reclaim.
  DELEGATED_AGENT_RESERVE_FRACTION = 0.5
  AGENT_RESERVE_ENV = "SYRUS_AGENT_RUN_MEMORY_RESERVE".freeze
  NO_RESERVATION = Reservation.new(bytes: 0, source: "none")

  @inflight = {}
  @monitor = Monitor.new

  class << self
    # Admission checks and records under this lock, so threads of one worker
    # process admitting at the same moment see each other's bookings.
    def synchronize(&) = @monitor.synchronize(&)

    def record!(run_id, bytes)
      return unless run_id && bytes.to_i.positive?

      synchronize { @inflight[run_id] = bytes.to_i }
    end

    def release!(run_id)
      return unless run_id

      synchronize { @inflight.delete(run_id) }
    end

    def reset!
      synchronize { @inflight.clear }
    end

    # Bookings recorded by this process for Runs that are still live. A Run
    # that reached a terminal state is dropped here, whether or not anything
    # released it.
    def inflight_bookings(excluding_run_id: nil)
      snapshot = synchronize { @inflight.dup }
      snapshot.delete(excluding_run_id)
      return {} if snapshot.empty?

      live = Run.where(id: snapshot.keys).where.not(state: Run::TERMINAL_STATES).pluck(:id)
      stale = snapshot.keys - live
      synchronize { stale.each { |id| @inflight.delete(id) } } if stale.any?
      snapshot.slice(*live)
    rescue StandardError => e
      Rails.logger.warn("[RunMemoryBooking] inflight prune failed: #{e.class}: #{e.message}")
      snapshot.to_h
    end

    def reservation_for(step)
      return NO_RESERVATION unless step
      return NO_RESERVATION if step.kind.in?(RunHostAdmission::LIGHTWEIGHT_STEP_KINDS)
      return grader_reservation(step) if step.kind == "grader"
      return Reservation.new(bytes: agent_reserve_bytes, source: "agent_reserve") if step.agentic?

      NO_RESERVATION
    end

    def agent_reserve_bytes
      configured = configured_agent_reserve_bytes
      return configured if configured

      return DEFAULT_AGENT_RESERVE_BYTES unless cgroup_delegation_state == "ready"

      (DEFAULT_AGENT_RESERVE_BYTES * DELEGATED_AGENT_RESERVE_FRACTION).floor
    end

    def cgroup_delegation_state
      CgroupDelegationProbe.capability["state"]
    rescue StandardError
      nil
    end

    # The host-wide booking as worker health publishes it. Runs admitted by
    # other processes that have not started yet are not visible from here;
    # admission itself sees its own process's.
    def snapshot(hostname:, now: Time.current)
      booking = new(hostname: hostname, active_runs: RunHostAdmission.occupying_runs(hostname: hostname, now: now))
      {
        "booked_bytes" => booking.booked_bytes,
        "booking_count" => booking.bookings.size,
        "agent_reserve_bytes" => agent_reserve_bytes,
        "cgroup_delegation_state" => cgroup_delegation_state
      }.compact
    rescue StandardError => e
      Rails.logger.warn("[RunMemoryBooking] snapshot failed: #{e.class}: #{e.message}")
      {}
    end

    private

    def grader_reservation(step)
      request = GraderResourceRequest.from_details(step.details&.dig("resources"))
      if request&.memory_bytes&.positive?
        return Reservation.new(bytes: clamp_to_ceiling(request.memory_bytes), source: "declared")
      end

      cores = request ? GraderResourceGrant.new(run: nil, request: request).booking_cores : 1
      Reservation.new(
        bytes: clamp_to_ceiling([ cores, 1 ].max * GraderResourceGrant::PARALLEL_PROCESS_MEMORY_BYTES),
        source: "undeclared_fallback"
      )
    end

    # Same ceiling a declaration is granted at: no more of the pod than the
    # adaptive cgroup budget would ever hand one process tree.
    def clamp_to_ceiling(bytes)
      limit = RunProcessParallelism.effective_memory_limit_bytes
      return bytes unless limit&.positive?

      [ bytes, (limit * GraderResourceGrant::MEMORY_LIMIT_FRACTION).floor ].min
    end

    def configured_agent_reserve_bytes
      raw = ENV[AGENT_RESERVE_ENV].to_s.strip
      return if raw.empty?

      GraderResourceRequest.parse(raw.match?(/\A\d+\z/) ? { "memory" => Integer(raw) } : { "memory" => raw })&.memory_bytes
    rescue ArgumentError
      Rails.logger.warn("[RunMemoryBooking] ignoring #{AGENT_RESERVE_ENV}=#{raw.inspect}: not a byte size")
      nil
    end
  end

  # active_runs: Runs that visibly occupy the host, with their steps and
  # spawned processes preloaded (RunHostAdmission.occupying_runs).
  def initialize(hostname:, active_runs:, excluding_run_id: nil)
    @hostname = hostname
    @active_runs = active_runs.reject { |run| run.id == excluding_run_id }
    @excluding_run_id = excluding_run_id
  end

  def booked_bytes
    bookings.sum { |booking| booking["booked_bytes"] }
  end

  # One entry per Run holding a reservation on this host, for the admission
  # diagnostics: what it reserved, what it has been seen using, what is left.
  def bookings
    @bookings ||= begin
      visible = active_runs.filter_map { |run| visible_booking(run) }
      visible_ids = active_runs.map(&:id)
      inflight = self.class.inflight_bookings(excluding_run_id: excluding_run_id).except(*visible_ids).map do |run_id, bytes|
        {
          "run_id" => run_id,
          "origin" => "admitted",
          "reserved_bytes" => bytes,
          "observed_rss_bytes" => 0,
          "booked_bytes" => bytes
        }
      end
      (visible + inflight).sort_by { |booking| booking["run_id"] }
    end
  end

  private

  attr_reader :hostname, :active_runs, :excluding_run_id

  def visible_booking(run)
    reservation = self.class.reservation_for(run.step)
    return unless reservation.bytes.positive?

    observed = observed_rss_bytes(run)
    {
      "run_id" => run.id,
      "step_kind" => run.step&.kind,
      "origin" => "running",
      "source" => reservation.source,
      "reserved_bytes" => reservation.bytes,
      "observed_rss_bytes" => observed,
      "booked_bytes" => [ reservation.bytes - observed, 0 ].max
    }
  end

  # Peak RSS of the Run's process trees still running here, as ProcessRunner
  # last persisted it. A process that has not reported yet counts as zero, so
  # its Run stays fully booked until it does.
  def observed_rss_bytes(run)
    run.spawned_processes
      .select { |process| process.hostname == hostname && process.finished_at.nil? }
      .sum { |process| process.resource_attribution.to_h["max_rss_bytes"].to_i }
  end
end
