class DistributedRunAdmissionRouter
  REROUTABLE_REASONS = %w[local_worker_pressure_critical host_resource_semaphore_busy].freeze
  MAX_BACKOFF = 2.minutes

  Decision = Data.define(:action, :queue_name, :delay, :details) do
    def reroute? = action == "reroute"
  end

  def self.call(...) = new(...).call

  def initialize(run:, admission:, now: Time.current)
    @run = run
    @admission = admission
    @now = now
  end

  def call
    return backoff unless reroutable?

    candidates = eligible_workers
    prior_exclusions = current_exclusions
    rejected_hostname = admission.details["hostname"].presence || SyrusVersion.hostname
    exclusions = (prior_exclusions + [ rejected_hostname ]).compact.uniq
    # Least-loaded, not first-fit. `find` returned whichever eligible host the
    # live-worker list happened to name first, so every refusal in a burst
    # chose the same one.
    alternative = candidates
      .reject { |candidate| exclusions.include?(candidate.fetch("hostname")) }
      .select { |candidate| healthy_with_headroom?(candidate) }
      .min_by { |candidate| [ committed_load(candidate.fetch("hostname")), candidate.fetch("hostname") ] }

    considered = candidates.map { |candidate| candidate_diagnostics(candidate, exclusions:) }
    if alternative
      return Decision.new(
        action: "reroute",
        queue_name: WorkerStorageIdentity.dispatch_queue_name(hostname: alternative.fetch("hostname")),
        delay: nil,
        details: {
          "routing_decision" => "healthy_alternative",
          "rejecting_worker" => rejected_hostname,
          "rejecting_reason" => admission.reason,
          "excluded_workers" => exclusions,
          "healthy_alternatives_considered" => considered,
          "routed_worker" => alternative.fetch("hostname"),
          # RunQueueResolver compacts its live-worker diagnostics, so a worker
          # that has not reported a storage key yet arrives with no
          # `worker_storage_key` entry at all rather than a nil one. `fetch`
          # turned that into a KeyError that escaped admission entirely and
          # failed the Run instead of rerouting it. Read it the way
          # candidate_diagnostics already does: an unknown storage key is a
          # fact to record about the chosen worker, not a routing failure.
          "routed_worker_storage_key" => alternative["worker_storage_key"]
        }
      )
    end

    # Every compatible worker has either rejected this Run in the current
    # routing cycle or lacks healthy headroom. Clear the exclusions after a
    # bounded delay so recovery is retried without bouncing continuously.
    Decision.new(
      action: "defer",
      queue_name: nil,
      delay: backoff_delay,
      details: {
        "routing_decision" => "all_eligible_workers_pressured",
        "rejecting_worker" => rejected_hostname,
        "rejecting_reason" => admission.reason,
        "excluded_workers" => [],
        "completed_exclusion_cycle" => exclusions,
        "healthy_alternatives_considered" => considered
      }
    )
  end

  private

  attr_reader :run, :admission, :now

  def reroutable?
    run.distributed_parallel_run? && admission.reason.in?(REROUTABLE_REASONS)
  end

  def backoff
    Decision.new(action: "defer", queue_name: nil, delay: admission.delay, details: {})
  end

  # Hostname is the one field every downstream step requires: it names the
  # dispatch queue and keys the load bookkeeping. Dropping an anonymous worker
  # here keeps the `fetch("hostname")` calls below honest rather than letting a
  # compacted-away hostname raise out of the middle of a routing decision.
  #
  # A host runs several SolidQueue processes, one per queue group: the one
  # that consumes this Run's queue is not the one listening on the host's
  # dispatch queue. Judging each process alone required one process to be
  # both, which none ever was, so no alternative was ever found and a
  # deferred Run kept bouncing back to the host that refused it. A host
  # qualifies when any of its processes is eligible and any listens on its
  # dispatch queue.
  def eligible_workers
    workers = Array(RunQueueResolver.resolve(run: run).details["live_workers"])
    workers.reject { |worker| worker["hostname"].blank? }.group_by { |worker| worker["hostname"] }.filter_map do |hostname, processes|
      eligible = processes.find { |worker| worker["eligible"] }
      next unless eligible

      dispatch_queue = WorkerStorageIdentity.dispatch_queue_name(hostname: hostname)
      queues = processes.flat_map { |worker| Array(worker["queues"]) }.uniq
      next unless queues.include?(dispatch_queue)

      diagnostics = processes.map { |worker| worker["capability_diagnostics"] }.find(&:present?)
      eligible.merge("queues" => queues, "capability_diagnostics" => diagnostics).compact
    end
  end

  # Per Run, like the deferral counts. The artifact is per Workflow, and the
  # parallel shards of one fanout each overwrite it, so reading the top-level
  # `excluded_workers` only when this Run was the last writer found an empty
  # list on nearly every refusal. The exclusion cycle never completed, the Run
  # never reached the backoff, and a shard bounced between busy hosts with no
  # delay hundreds of times an hour.
  def current_exclusions
    artifact = admission_artifact
    by_run = artifact["excluded_workers_by_run"]
    return Array(by_run[run.id.to_s]).map(&:to_s) if by_run.is_a?(Hash) && by_run.key?(run.id.to_s)
    return [] unless artifact["run_id"].to_i == run.id

    Array(artifact["excluded_workers"]).map(&:to_s)
  end

  def admission_artifact
    @admission_artifact ||= Workflow.find_by(id: run.workflow_id)&.artifact("run_host_admission").to_h
  end

  def latest_sample(hostname)
    @latest_samples ||= WorkerHostHealthSample
      .worker_role
      .where("observed_at >= ?", now - RunHostAdmission::HOST_SAMPLE_WINDOW)
      .order(observed_at: :desc, id: :desc)
      .to_a
      .group_by(&:hostname)
      .transform_values(&:first)
    @latest_samples[hostname]
  end

  def healthy_with_headroom?(candidate)
    sample = latest_sample(candidate.fetch("hostname"))
    return false unless sample
    return false unless WorkerHealthSampleAnalysis.health_for(sample).fetch(:level).to_s == "ok"
    return false if grader_cpu_booked_on?(candidate)

    committed_load(candidate.fetch("hostname")) < compute_capacity(candidate) * RunHostAdmissionCapacity::FANOUT_RUNS_PER_CPU
  end

  # The same CPU booking RunHostAdmission refuses with, judged for the
  # candidate. The run-count headroom above cannot see it: a host running two
  # whole-host shards has two Runs on sixteen CPUs and looks nearly empty, yet
  # its cores are fully booked and it refuses the shard as soon as it arrives.
  # Routing there anyway only moved the refusal to the next host.
  def grader_cpu_booked_on?(candidate)
    return false unless run.step&.kind == "grader"

    request = GraderResourceRequest.from_details(run.step.details&.dig("resources"))
    return false unless request

    grant = GraderResourceGrant.new(
      run: run,
      request: request,
      hostname: candidate.fetch("hostname"),
      host_capacity: grant_capacity(candidate),
      count_inflight: false
    )
    return false unless grant.cpu_booked?

    # A bounded grader stops waiting for its cores after RunHostAdmission's
    # patience and starts where it is, so any host may take it then.
    grant.whole_host? || run.created_at.nil? || run.created_at > now - RunHostAdmission::CPU_MIN_PATIENCE
  end

  # RunProcessParallelism.host_capacity's rule, applied to the candidate's
  # published CPU count rather than this host's.
  def grant_capacity(candidate)
    [ (compute_capacity(candidate) * RunProcessParallelism::CPU_UTILIZATION).floor, 1 ].max
  end

  # The candidate's own CPU count, as it publishes it. The deciding process
  # runs on the host that refused the Run, so its own count says nothing about
  # the candidate: a small host judged a large one full, and a large one
  # stacked a burst onto a small one. Falls back to the local count only when
  # the candidate has published nothing.
  def compute_capacity(candidate)
    diagnostics = candidate["capability_diagnostics"].presence ||
      latest_sample(candidate.fetch("hostname"))&.capability_diagnostics
    capacity = diagnostics.to_h.dig("admission_capacity", "host_compute_capacity").to_i
    capacity.positive? ? capacity : RunHostAdmissionCapacity.host_compute_capacity
  end

  # Everything already committed to a host: what is running on it, plus what
  # is waiting on its dispatch queue.
  #
  # The running count alone is what let a burst stack up. Each refusal was
  # routed independently, and each one saw a target with one run active and
  # five threads' worth of room -- so the same host was chosen again and
  # again. 53 Runs ended up queued behind one host's three threads while
  # three other hosts sat idle, and a Run on a `worker-<hostname>` queue can
  # only ever be claimed by that host. Counting the queue closes the loop:
  # once a host holds capacity's worth of work, it stops looking empty.
  def committed_load(hostname)
    @committed_load ||= {}
    @committed_load[hostname] ||= active_compute_runs(hostname) + pending_dispatch_depth(hostname)
  end

  # Depth of a host's dispatch queue: work routed to it that no thread has
  # picked up yet. Claimed executions are deliberately excluded -- those are
  # already counted by active_compute_runs.
  def pending_dispatch_depth(hostname)
    queue = WorkerStorageIdentity.dispatch_queue_name(hostname: hostname)
    SolidQueue::ReadyExecution.where(queue_name: queue).count +
      SolidQueue::ScheduledExecution.where(queue_name: queue).count
  rescue ActiveRecord::ActiveRecordError, NameError
    # The queue lives on its own connection and its tables are not loaded in
    # the test environment (single-database). A queue we cannot read must not
    # fail admission: fall back to the running-only view.
    0
  end

  # Same placement rule as RunHostAdmission#active_run_scope: a distributed
  # grader counts where its processes run, not on its workflow's home host.
  def active_compute_runs(hostname)
    Run.where(state: "running")
      .joins(step: :workflow)
      .left_outer_joins(:spawned_processes)
      .where(
        "(workflows.worker_hostname = :hostname AND steps.placement_policy <> :distributed_placement) OR " \
          "(spawned_processes.hostname = :hostname AND spawned_processes.finished_at IS NULL)",
        hostname: hostname, distributed_placement: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT
      )
      .distinct
      .count
  end

  def candidate_diagnostics(candidate, exclusions:)
    hostname = candidate.fetch("hostname")
    sample = latest_sample(hostname)
    health = sample ? WorkerHealthSampleAnalysis.health_for(sample).stringify_keys : { "level" => "unknown", "reasons" => [] }
    {
      "hostname" => hostname,
      "worker_storage_key" => candidate["worker_storage_key"],
      "health" => health,
      "active_compute_runs" => active_compute_runs(hostname),
      "pending_dispatch_depth" => pending_dispatch_depth(hostname),
      "committed_load" => committed_load(hostname),
      "host_compute_capacity" => compute_capacity(candidate),
      "excluded" => exclusions.include?(hostname),
      "healthy_headroom" => !exclusions.include?(hostname) && healthy_with_headroom?(candidate)
    }
  end

  def backoff_delay
    prior = admission_artifact
    counts = prior["deferral_counts"]
    count = if counts.is_a?(Hash) && counts.key?(run.id.to_s)
      counts[run.id.to_s].to_i
    else
      prior["run_id"].to_i == run.id ? prior["deferral_count"].to_i : 0
    end
    [ admission.delay * (2**[ count, 2 ].min), MAX_BACKOFF ].min
  end
end
