# Decides whether this worker starts a queued Run now.
#
# Measured, not predicted. A worker takes more work while it is demonstrably
# healthy and backs off when it demonstrably is not:
#
#   * live memory pressure (PSI) over its ceiling defers everything guarded;
#   * measured free memory -- the pod limit minus a working set that excludes
#     reclaimable cache and slab -- below a fixed floor defers everything
#     guarded;
#   * compute work (everything but provider-bound agent turns) is bounded by
#     HostConcurrencyTarget, which grows while the worker is full and healthy
#     and halves when it is pressured;
#   * memory already promised to Runs admitted here that have not grown into
#     it yet (RunMemoryBooking) counts as used: a candidate that books memory
#     is refused unless the limit minus the working set, the bookings and its
#     own reservation still leaves the floor.
#
# This replaced an allocator that charged every Run a predicted cost -- compute
# units, learned and fallback memory reservations, a reserve held back for agent
# turns, one whole-host grader per worker, an admission stagger. Each piece was
# sized for the worst case, and together they kept workers at a fraction of
# their CPU and memory refusing work while landing graders queued for hours.
# Overload is now bounded by the controller's halving and by the cgroup limits
# on spawned processes, and made cheap by the infrastructure retry of a Run a
# worker loses -- rather than prevented by refusing work up front.
#
# The memory booking is the one forward-looking term, and it is deliberately
# narrow: a measured snapshot cannot see a burst of Runs admitted within
# seconds of each other, and a pod without cgroup delegation has no per-Run
# limit to stop them, so a burst grew into OOM kills that took every Run on the
# worker. A booking lasts only until the Run's processes show up in the
# measurement, and a Run alone on a host is never refused for its own size.
class RunHostAdmission
  Decision = Data.define(:action, :reason, :delay, :details) do
    def admit? = action == "admit"
    def defer? = action == "defer"
  end

  HOST_SAMPLE_WINDOW = WorkflowAdmissionBudget::HOST_SAMPLE_WINDOW
  LIVENESS_WINDOW = 10.minutes
  RETRY_DELAY = 30.seconds
  # Free memory below this refuses new guarded work: enough for one more
  # process to start without pushing the pod into reclaim it cannot win.
  MEMORY_HEADROOM_FLOOR = 2.gigabytes
  # avg10 share of time at least one task stalled on memory. A few percent is
  # ordinary reclaim; sustained double digits means the host is thrashing.
  MEMORY_PRESSURE_CEILING = 10.0
  VISUAL_DIFF_STEP_KIND = "visual_diff"
  LIGHTWEIGHT_STEP_KINDS = %w[mergeability_preflight].freeze
  IO_BOUND_DIMENSIONS = %i[io_pressure].freeze
  CPU_DIMENSIONS = %i[cpu cpu_pressure].freeze
  # Steps that run test suites: they make the CPU load, so they still defer
  # for it even when pinned to a workspace.
  CPU_BOUND_GRADER_STEP_KINDS = %w[grader preflight_grader].freeze
  BACKGROUND_TRIGGER_KINDS = %w[main_grader main_branch_repair agent_insight].freeze
  BUSY_REASON = "host_resource_semaphore_busy".freeze

  def self.call(...) = new(...).call

  def initialize(run:, queue_name: nil, now: Time.current)
    @run = run
    @queue_name = queue_name.to_s.presence
    @now = now
  end

  def call
    return admit("not_queued") unless run&.queued?
    return admit("non_compute_queue") unless compute_queue?
    return admit("missing_execution_graph") unless workflow && step
    return admit("control_plane_step") if control_plane_step?
    return defer("local_worker_pressure_critical") if critical_local_pressure?
    return admit("admission_control_disabled") unless AdmissionControl.enabled?
    return defer("landing_work_has_priority") if background_work_should_yield?
    return admit("resource_guard_not_needed") if step.kind.in?(LIGHTWEIGHT_STEP_KINDS)
    return busy("memory_pressure") if memory_pressure_exceeded?
    return busy("memory_headroom") if memory_headroom_low?
    return guarded_admission unless cpu_reserving_grader_grant

    # Read this host's CPU bookings and record our own as one step, across
    # every worker process on the host (GraderResourceGrant.with_admission_lock).
    GraderResourceGrant.with_admission_lock { guarded_admission }
  end

  # Runs that occupy `hostname` now: a process one of them spawned is still
  # running there, or -- for steps that work in the workflow's shared
  # workspace -- it is that workspace's home host and the Run shows credible
  # current ownership (a fresh heartbeat, a recent start, or a recently
  # touched runtime session). A distributed grader runs from an immutable
  # checkout on whichever worker claimed it, so the workflow's home host says
  # nothing about where it runs.
  def self.occupying_run_scope(hostname:, excluding_run_id: nil, now: Time.current)
    scope = Run
      .where(state: "running")
      .joins(step: :workflow)
      .left_outer_joins(:spawned_processes)
      .where(
        [
          "(spawned_processes.hostname = :hostname AND spawned_processes.finished_at IS NULL)",
          "(workflows.worker_hostname = :hostname AND steps.placement_policy <> :distributed_placement " \
            "AND (#{FRESH_HEARTBEAT_SQL} OR #{LIVE_RUNTIME_SESSION_SQL}))"
        ].join(" OR "),
        hostname: hostname, cutoff: now - LIVENESS_WINDOW, distributed_placement: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
      )
      .distinct
    excluding_run_id ? scope.where.not(id: excluding_run_id) : scope
  end

  def self.occupying_runs(hostname:, excluding_run_id: nil, now: Time.current)
    occupying_run_scope(hostname:, excluding_run_id:, now:).preload(:step, :spawned_processes).to_a
  end

  FRESH_HEARTBEAT_SQL =
    "runs.last_heartbeat_at >= :cutoff OR (runs.last_heartbeat_at IS NULL AND runs.started_at >= :cutoff)".freeze
  LIVE_RUNTIME_SESSION_SQL =
    "EXISTS (SELECT 1 FROM runtime_sessions rs WHERE rs.run_id = runs.id " \
      "AND rs.state NOT IN ('failed', 'stopped') AND rs.updated_at >= :cutoff)".freeze
  private_constant :FRESH_HEARTBEAT_SQL, :LIVE_RUNTIME_SESSION_SQL

  private

  attr_reader :run, :queue_name, :now

  def guarded_admission
    return busy("grader_cpu_booked") if grader_cpu_booked?
    return busy("grader_cpu_min_unavailable") if grader_below_cpu_min?
    if !provider_bound_candidate? && active_compute_run_count >= concurrency_target
      return busy("concurrency_target")
    end
    return busy("memory_headroom") unless book_memory!
    return admit("provider_bound_step") if provider_bound_candidate?

    book_cpu_reserving_grader!
    admit("host_capacity_available")
  end

  # A grader that declared its cores goes where they are free. The busy
  # refusal is reroutable, so DistributedRunAdmissionRouter hands it to the
  # least-loaded healthy worker instead of stacking it on a host whose CPUs
  # are taken. A whole-host grader always waits for one. A bounded grader
  # waits at most CPU_MIN_PATIENCE and then starts where it is, like a
  # whole-host grader below its cpu_min: a fleet without free cores makes it
  # slower, never stuck.
  def grader_cpu_booked?
    grant = cpu_reserving_grader_grant
    return false unless grant&.cpu_booked?
    return true if grant.whole_host?

    run.created_at.nil? || run.created_at > now - CPU_MIN_PATIENCE
  end

  # A whole-host grader that declared a `cpu_min` waits for a host that can
  # grant it, rather than starting narrow and setting the round's wall time
  # (see GraderResourceGrant#below_cpu_min?). The refusal is reroutable, so it
  # moves to a worker that can. It is a preference, not a gate: once a Run has
  # waited CPU_MIN_PATIENCE it starts on whatever this host can give, so a
  # fleet with no large-enough free host is slower, never stuck.
  CPU_MIN_PATIENCE = 10.minutes

  def grader_below_cpu_min?
    grant = cpu_reserving_grader_grant
    return false unless grant&.below_cpu_min?

    run.created_at.nil? || run.created_at > now - CPU_MIN_PATIENCE
  end

  # A Run that would book memory is admitted only while the limit, less the
  # measured working set, everything already booked here and its own
  # reservation, still leaves MEMORY_HEADROOM_FLOOR. Two exceptions keep it
  # from refusing work forever: a Run alone among this host's bookings is
  # judged by the measured floor only, so a large grader still starts on an
  # idle worker; and a Run that has waited MEMORY_BOOKING_PATIENCE stops
  # counting its own reservation, so it starts as soon as the bookings already
  # here leave the floor -- slower on a committed fleet, never stuck. The
  # refusal is the reroutable busy reason, so a distributed grader moves to a
  # worker with room in the meantime.
  #
  # Checked and recorded under RunMemoryBooking's lock: threads of one worker
  # admitting together must each see the others' bookings.
  MEMORY_BOOKING_PATIENCE = CPU_MIN_PATIENCE

  def book_memory!
    return true unless candidate_memory_reservation.bytes.positive?

    RunMemoryBooking.synchronize do
      @memory_booking = nil
      return false if memory_booked_out?

      RunMemoryBooking.record!(run.id, candidate_memory_reservation.bytes)
      true
    end
  end

  def memory_booked_out?
    return false unless memory_headroom_bytes
    return false if memory_booking.bookings.empty?

    memory_available_after_booking_bytes - candidate_memory_charge_bytes < MEMORY_HEADROOM_FLOOR
  end

  def memory_available_after_booking_bytes
    return unless memory_headroom_bytes

    memory_headroom_bytes - memory_booking.booked_bytes
  end

  def candidate_memory_charge_bytes
    memory_booking_patience_elapsed? ? 0 : candidate_memory_reservation.bytes
  end

  def memory_booking_patience_elapsed?
    run.created_at.present? && run.created_at <= now - MEMORY_BOOKING_PATIENCE
  end

  def candidate_memory_reservation
    @candidate_memory_reservation ||= RunMemoryBooking.reservation_for(step)
  end

  def memory_booking
    @memory_booking ||= RunMemoryBooking.new(hostname: hostname, active_runs: active_runs, excluding_run_id: run.id)
  end

  # Shards of one fan-out are claimed within seconds of each other, minutes
  # before any of them spawns a process, so the spawned-process view alone
  # shows every one of them an empty host. Booking the admitted grader in the
  # grant's in-flight registry closes that window; its real grant replaces the
  # entry when it spawns, and the registry drops it once the Run is terminal.
  def book_cpu_reserving_grader!
    grant = cpu_reserving_grader_grant
    GraderResourceGrant.record_inflight!(run.id, grant.booking_cores) if grant
  end

  # The grant of a grader admission places by its declared cores: a
  # whole-host grader, or a bounded one that declared more than one core.
  def cpu_reserving_grader_grant
    return @cpu_reserving_grader_grant if defined?(@cpu_reserving_grader_grant)

    @cpu_reserving_grader_grant =
      if step.kind == "grader" && GraderResourceRequest.from_details(step.details&.dig("resources"))
        grant = GraderResourceGrant.new(run: run, hostname: hostname)
        grant if grant.reserves_cpu?
      end
  end

  def admit(reason)
    Syrus::Metrics.counter(:syrus_admission_decisions_total).increment(tags: { decision: "admit", reason: reason })
    Decision.new(action: "admit", reason: reason, delay: nil, details: basic_details(reason))
  end

  def defer(reason, binding_term: nil)
    Syrus::Metrics.counter(:syrus_admission_decisions_total).increment(tags: { decision: "defer", reason: reason })
    Decision.new(action: "defer", reason: reason, delay: RETRY_DELAY, details: details(reason, binding_term))
  end

  def busy(binding_term) = defer(BUSY_REASON, binding_term: binding_term)

  def details(reason, binding_term)
    basic_details(reason).merge(
      "resource_guard_binding_terms" => [ binding_term ].compact,
      "active_compute_run_count" => active_compute_run_count,
      "concurrency_target" => concurrency_target,
      "host_cpu_count" => host_cpu_count,
      "host_memory_limit_bytes" => host_memory_limit_bytes,
      "current_memory_bytes" => current_memory_bytes,
      "memory_headroom_bytes" => memory_headroom_bytes,
      "memory_headroom_floor_bytes" => MEMORY_HEADROOM_FLOOR,
      "memory_booked_bytes" => memory_booking.booked_bytes,
      "memory_available_after_booking_bytes" => memory_available_after_booking_bytes,
      "memory_bookings" => memory_booking.bookings,
      "candidate_memory_reservation_bytes" => candidate_memory_reservation.bytes,
      "candidate_memory_reservation_source" => candidate_memory_reservation.source,
      "agent_memory_reserve_bytes" => RunMemoryBooking.agent_reserve_bytes,
      "cgroup_delegation_state" => RunMemoryBooking.cgroup_delegation_state,
      "active_run_liveness_evidence" => active_run_liveness_evidence,
      "active_run_ids" => active_run_liveness_evidence.map { |evidence| evidence["run_id"] }
    ).compact
  end

  def basic_details(reason)
    {
      "reason" => reason,
      "hostname" => hostname,
      "worker_storage_key" => local_sample&.worker_storage_key,
      "sample_observed_at" => local_sample&.observed_at&.iso8601,
      "sample_health" => local_health,
      "step_kind" => step&.kind,
      "workflow_id" => workflow&.id,
      "run_id" => run&.id,
      "queue_name" => queue_name,
      "sticky_resume_queue" => queue_name.to_s.start_with?("resume-"),
      "memory_pressure_some" => memory_pressure_some,
      "memory_pressure_ceiling" => memory_pressure_ceiling
    }.compact
  end

  def control_plane_step?
    step.placement_policy == Step::PlacementPolicy::CONTROL_PLANE
  end

  def compute_queue?
    Workflow::TriggerKind.template_for(run.trigger_kind).queue_name.in?(%i[runs merges])
  rescue ArgumentError
    false
  end

  # IO pressure is produced by the disk-bound work on a host. An agent turn
  # spends nearly all of its wall time waiting on a provider API, so IO
  # pressure alone does not defer it. Memory and disk space defer everything,
  # because their overshoot kills a process instead of slowing it.
  #
  # CPU saturation only slows work down. A step pinned to this workflow's
  # workspace can run nowhere else, so it is not deferred for CPU: graders are
  # movable and kept the workspace's host at 100% CPU, and deferring there
  # held agent steps (test_plan, visual_review) for over an hour while every
  # Job stacked behind them waited. Graders still defer for CPU.
  def critical_local_pressure?
    return false unless local_health["level"] == "critical"

    ignored = []
    ignored |= IO_BOUND_DIMENSIONS if provider_bound_candidate?
    ignored |= CPU_DIMENSIONS if pinned_to_workspace_non_grader?
    return true if ignored.empty?

    (critical_health_dimensions - ignored).any?
  end

  def pinned_to_workspace_non_grader?
    step.placement_policy == Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE && !step.kind.in?(CPU_BOUND_GRADER_STEP_KINDS)
  end

  def critical_health_dimensions
    @critical_health_dimensions ||= local_sample ? WorkerHealthSampleAnalysis.critical_dimensions_for(local_sample) : []
  end

  # Agent turns are provider-bound and their real cost shows up in the
  # measurements, so they are not charged against the compute target.
  # visual_diff drives a browser and a preview app of its own, so it is.
  def provider_bound_candidate?
    step.agentic? && step.kind != VISUAL_DIFF_STEP_KIND
  end

  def background_work_should_yield?
    run.trigger_kind.to_s.in?(BACKGROUND_TRIGGER_KINDS) && local_health_warning? && active_landing_work_for_repository?
  end

  def active_landing_work_for_repository?
    Workflow
      .joins(:job)
      .where(jobs: { repository_id: workflow.job.repository_id })
      .where(state: Workflow::TriggerKind::ACTIVE_STATES)
      .where(trigger_kind: WorkDefinitions.landing_workflow_kinds)
      .where.not(id: workflow.id)
      .exists?
  end

  def local_health_warning?
    WorkerHealthSampleAnalysis::LEVEL_ORDER.fetch(local_health.fetch("level"), 0) >=
      WorkerHealthSampleAnalysis::LEVEL_ORDER.fetch("warning")
  end

  def local_health
    @local_health ||= (local_sample ? WorkerHealthSampleAnalysis.health_for(local_sample) : { level: "unknown", reasons: [] }).stringify_keys
  end

  def local_sample
    @local_sample ||= WorkerHostHealthSample
      .where(hostname: hostname)
      .where("observed_at >= ?", now - HOST_SAMPLE_WINDOW)
      .order(observed_at: :desc)
      .first
  end

  def memory_pressure_exceeded?
    memory_pressure_some.present? && memory_pressure_some >= memory_pressure_ceiling
  end

  def memory_pressure_some
    @memory_pressure_some ||= memory_pressure_snapshot["memory_pressure_some"]
  end

  def memory_pressure_snapshot
    @memory_pressure_snapshot ||= (WorkerHostHealthSampler.memory_pressure_snapshot || {}).stringify_keys
  rescue StandardError
    {}
  end

  def memory_pressure_ceiling
    Float(ENV.fetch("SYRUS_MEMORY_PRESSURE_CEILING", MEMORY_PRESSURE_CEILING))
  rescue ArgumentError, TypeError
    MEMORY_PRESSURE_CEILING
  end

  def memory_headroom_low?
    memory_headroom_bytes.present? && memory_headroom_bytes < MEMORY_HEADROOM_FLOOR
  end

  def memory_headroom_bytes
    return unless host_memory_limit_bytes && current_memory_bytes

    host_memory_limit_bytes - current_memory_bytes
  end

  def host_memory_limit_bytes
    @host_memory_limit_bytes ||= RunProcessParallelism.effective_memory_limit_bytes
  end

  def current_memory_bytes
    @current_memory_bytes ||= RunProcessParallelism.current_memory_bytes
  end

  def host_cpu_count
    @host_cpu_count ||= RunProcessParallelism.cpu_detection.count
  end

  # Pressure that should shrink the target: memory stalling at half the
  # deferral ceiling, or the memory dimension at warning or worse. CPU is
  # deliberately not here: a worker running graders shows CPU pressure because
  # it is busy, and halving on it collapsed a freshly restarted worker's target
  # from 8 to 1 within minutes while it had 13 GB free and no memory stall.
  def pressured?
    return true if memory_pressure_some.present? && memory_pressure_some >= memory_pressure_ceiling / 2
    return false unless local_sample

    WorkerHealthSampleAnalysis.dimensions_at_least(local_sample, "warning").include?(:memory)
  end

  # CPU at its target utilization (the health analysis warns at 90% used):
  # stop growing, but keep what is running. CPU contention slows work down;
  # it does not kill it.
  def saturated?
    return false unless local_sample

    (WorkerHealthSampleAnalysis.dimensions_at_least(local_sample, "warning") & CPU_DIMENSIONS).any?
  end

  def concurrency_target
    @concurrency_target ||= HostConcurrencyTarget.new(cpus: host_cpu_count, now: now)
      .observe!(active: active_compute_run_count, pressured: pressured?, saturated: saturated?)
  end

  def active_compute_run_count
    @active_compute_run_count ||= active_run_scope
      .where.not(steps: { kind: Step::AGENTIC_KINDS - [ VISUAL_DIFF_STEP_KIND ] })
      .where.not(steps: { kind: LIGHTWEIGHT_STEP_KINDS })
      .count
  end

  def active_run_scope
    self.class.occupying_run_scope(hostname: hostname, excluding_run_id: run.id, now: now)
  end

  def active_runs
    @active_runs ||= active_run_scope.preload(:step, :spawned_processes).to_a
  end

  # Auditable evidence for every Run currently counted against this host.
  def active_run_liveness_evidence
    @active_run_liveness_evidence ||= begin
      cutoff = now - LIVENESS_WINDOW
      runs = active_runs
      session_run_ids = RuntimeSession.active.where(run_id: runs.map(&:id)).where("updated_at >= ?", cutoff).distinct.pluck(:run_id)
      runs.map do |active_run|
        heartbeat = active_run.last_heartbeat_at
        {
          "run_id" => active_run.id,
          "step_kind" => active_run.step&.kind,
          "unfinished_spawned_process" => active_run.spawned_processes.any? { |sp| sp.hostname == hostname && sp.finished_at.nil? },
          "fresh_heartbeat" => heartbeat.present? && heartbeat >= cutoff,
          "last_heartbeat_at" => heartbeat&.iso8601,
          "started_at" => active_run.started_at&.iso8601,
          "active_runtime_session" => session_run_ids.include?(active_run.id)
        }
      end.sort_by { |evidence| evidence["run_id"] }
    end
  end

  def hostname
    @hostname ||= SyrusVersion.hostname
  end

  def workflow
    @workflow ||= run.workflow
  end

  def step
    @step ||= run.step
  end
end
