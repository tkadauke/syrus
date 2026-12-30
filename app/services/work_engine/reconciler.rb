require "set"

module WorkEngine
  class Reconciler
    STALE_AGENT_BLOCKED_WORKFLOW_THRESHOLD = ENV.fetch("SYRUS_STALE_AGENT_BLOCKED_WORKFLOW_HOURS", "24").to_f.hours
    # Solid Queue 1.7.2 records the exact semaphore row acquired by a job and
    # requires that identity again when releasing it. Inline reconciles use an
    # ActiveJob instance rather than a persisted SolidQueue::Job, so adapt the
    # concurrency contract explicitly instead of letting a release target a
    # newer semaphore that happens to reuse the same key.
    class SemaphoreLock
      attr_reader :acquired_semaphore_id

      def initialize(job)
        @job = job
      end

      def acquire
        @acquired_semaphore_id = SolidQueue::Semaphore.wait(self)
        acquired_semaphore_id.present?
      end

      def release = SolidQueue::Semaphore.signal(self)
      def concurrency_key = @job.concurrency_key
      def concurrency_limit = @job.concurrency_limit
      def concurrency_duration = @job.concurrency_duration
      def acquired_concurrency_limit = concurrency_limit
    end

    ORPHAN_RUN_GRACE_PERIOD = ReapStaleRunsJob::ORPHAN_RUN_GRACE_PERIOD
    DETACHED_WORKER_EVIDENCE_GRACE = 3.minutes
    NON_AGENTIC_NO_PROCESS_GRACE = 3.minutes
    QUEUE_STARVATION_AFTER = 10.minutes
    HEALTHY_REENQUEUE_LOOP_AFTER = 1.hour
    # A claim this old cannot still be starting. Deliberately generous -- a real
    # agent run legitimately takes many minutes, and a few of them hours -- and
    # deliberately independent of the worker's heartbeat, which is the gap this
    # closes: a worker whose node went NotReady kept heartbeating to SolidQueue
    # from a container the kubelet had stopped managing, held four claims for
    # between two and four hours, and never advanced any of their Runs past
    # `queued`. Every existing staleness check requires the process to have
    # stopped heartbeating first, so nothing looked at it, and because the work
    # was pinned to that worker's storage-affinity resume queue no other worker
    # was eligible either. Five idle workers, two starved Jobs, no detection.
    WEDGED_QUEUE_CLAIM_AFTER = 3.hours
    # The running-Run counterpart. A live queue claim proves the worker
    # process is alive, not that the thread running this Run is: a grader
    # thread once hung inside its worker for hours after its last command,
    # with no child process and no heartbeat, while the worker kept the claim
    # and heartbeated to SolidQueue. Long Ruby-side operations heartbeat
    # through RunHeartbeat.during and commands heartbeat through their output,
    # so this long without either, and with no live spawned process, is a
    # wedged thread rather than slow work.
    WEDGED_RUNNING_RUN_AFTER = 1.hour
    RESOURCE_CONGESTION_CHECK_AFTER = 5.minutes
    RATE_LIMIT_CHECK_AFTER = 10.minutes

    AFFECTED_ID_KEYS = %i[job_ids workflow_ids step_ids run_ids work_intent_ids work_unit_ids solid_queue_job_ids spawned_process_ids].freeze
    NONRETRYABLE_CLASSIFICATIONS = %w[
      git_conflict
      git_non_fast_forward
      no_changes_produced
      semantic_failure
    ].freeze
    DELIBERATE_CANCELLED_WORKFLOW_REASONS = %w[
      job_closed
      operator_cancelled
      operator_stale_work_repair
      external_pr_closed
      external_pr_merged
      no_changes
    ].freeze

    Issue = Data.define(
      :kind,
      :severity,
      :evidence,
      :affected_ids,
      :safe_to_auto_repair,
      :recommended_repair_action,
      :retry_after,
      :check_after,
      :explanation
    ) do
      def initialize(kind:, severity:, evidence:, affected_ids:, safe_to_auto_repair:, recommended_repair_action:, explanation:, retry_after: nil, check_after: nil)
        super(
          kind: kind.to_s,
          severity: severity.to_s,
          evidence: evidence.deep_stringify_keys,
          affected_ids: affected_ids.slice(*AFFECTED_ID_KEYS).transform_values { |ids| Array(ids).compact.uniq },
          safe_to_auto_repair: !!safe_to_auto_repair,
          recommended_repair_action: recommended_repair_action.to_s,
          retry_after: retry_after,
          check_after: check_after,
          explanation: explanation.to_s
        )
      end

      def as_json(*)
        {
          kind: kind,
          severity: severity,
          evidence: evidence,
          affected_ids: affected_ids,
          safe_to_auto_repair: safe_to_auto_repair,
          recommended_repair_action: recommended_repair_action,
          retry_after: retry_after&.iso8601,
          check_after: check_after&.iso8601,
          explanation: explanation
        }
      end
    end

    Snapshot = Data.define(
      :source,
      :captured_at,
      :job_ids,
      :workflow_ids,
      :step_ids,
      :run_ids,
      :work_intent_ids,
      :work_unit_ids,
      :solid_queue_available,
      :solid_queue_jobs,
      :solid_queue_processes,
      :solid_queue_pauses,
      :spawned_process_ids,
      :instance_version_ids,
      :main_health,
      :rate_limits,
      :workspaces
    ) do
      def as_json(*)
        {
          source: source,
          captured_at: captured_at.iso8601,
          job_ids: job_ids,
          workflow_ids: workflow_ids,
          step_ids: step_ids,
          run_ids: run_ids,
          work_intent_ids: work_intent_ids,
          work_unit_ids: work_unit_ids,
          solid_queue_available: solid_queue_available,
          solid_queue_jobs: solid_queue_jobs,
          solid_queue_processes: solid_queue_processes,
          solid_queue_pauses: solid_queue_pauses,
          spawned_process_ids: spawned_process_ids,
          instance_version_ids: instance_version_ids,
          main_health: main_health,
          rate_limits: rate_limits.map(&:as_json),
          workspaces: workspaces
        }
      end
    end

    Result = Data.define(:source, :captured_at, :snapshot, :issues, :repair_plans, :repair_executions) do
      def issue_kinds = issues.map(&:kind)
      def ok? = issues.empty?

      def as_json(*)
        {
          source: source,
          captured_at: captured_at.iso8601,
          snapshot: snapshot.as_json,
          issues: issues.map(&:as_json),
          repair_plans: repair_plans.map(&:as_json),
          repair_executions: repair_executions.map(&:as_json)
        }
      end
    end

    def self.call(...) = new(...).call

    # When a queued Step that already has Runs is waiting for a fresh one: every
    # Run is terminal, nothing else is pending for it, and the Step or its
    # Workflow was reopened after the latest Run ended. Returns that reopen's
    # time, or nil. A retry or a provider backoff leaves a Step in this shape
    # until its Run is created, so "no Run was created" means no Run since the
    # reopen, for the classifier and the repair alike.
    # A queued Step the required-review barrier holds keeps the Run the barrier
    # cancelled without cascading (ImmutableReviewHeadBarrier
    # .cancel_run_without_cascade!). It waits for a Run exactly like a Step
    # with none: the resume repair re-enters the dispatcher, which
    # rematerializes a lost review of the new HEAD (M92). Returns when its
    # last Run ended, for the grace.
    # A Workflow is not finished while a Step it reopened still waits for its
    # Run. The Step's projection reads its old terminal Run, so it is no
    # projected-active descendant, and finishing the Workflow from its terminal
    # descendants read that old Run (or a cleanup-cancelled tail after it) as
    # the outcome and failed the Workflow under the retry (F208).
    def self.step_awaiting_reopened_run?(workflow)
      workflow.steps.select(&:queued?).any? do |step|
        reopened_awaiting_run_at(step) || barrier_held_awaiting_run_at(step) || retry_not_before_pending?(step)
      end
    end

    def self.retry_not_before_pending?(step)
      value = step.details.to_h[StepDispatcher::RETRY_NOT_BEFORE_DETAIL]
      value.present? && step.runs.any? && Time.zone.parse(value.to_s)&.future? || false
    rescue ArgumentError
      false
    end

    def self.barrier_held_awaiting_run_at(step)
      return nil unless step&.awaiting_run?

      runs = step.runs.to_a
      return nil if runs.empty? || !runs.all?(&:terminal?)
      return nil if Workflows::ImmutableReviewHeadBarrier.satisfied_for?(step)

      runs.filter_map(&:finished_at).max
    end

    def self.reopened_awaiting_run_at(step)
      return nil unless step&.awaiting_run?

      runs = step.runs.to_a
      return nil if runs.empty? || !runs.all?(&:terminal?)

      latest_end = runs.filter_map(&:finished_at).max
      return nil if latest_end.blank?

      StateTransition
        .where(event_name: "reopen", created_at: latest_end..)
        .where(
          "(subject_type = 'Workflow' AND subject_id = ?) OR (subject_type = 'Step' AND subject_id = ?)",
          step.workflow_id, step.id
        )
        .maximum(:created_at)
    end

    def self.request(source:, job: nil, workflow: nil, run: nil, work_intent: nil)
      args = {
        source: source.to_s,
        job_id: job&.id,
        workflow_id: workflow&.id,
        run_id: run&.id
      }
      args[:work_intent_id] = work_intent.id if work_intent
      WorkEngine::ReconcileJob.perform_later(**args)
    end

    # Synchronous counterpart to .request for admin/operator call sites that
    # need an inline Result to report back immediately (e.g. the "reap stale
    # runs now" admin action) instead of enqueuing ReconcileJob. Acquires the
    # exact SolidQueue semaphore key ReconcileJob's limits_concurrency guard
    # would use for the same job/workflow/run/work_intent/global scope, so an
    # inline call can never run concurrently with an enqueued/running
    # ReconcileJob (or another inline call) for that scope -- closing the
    # race behind a production run storm, where two
    # concurrent reconcile passes read the same stale state and both decided
    # to repair it.
    #
    # Returns nil, without evaluating anything, when a concurrent reconcile
    # already holds the lock for this scope -- callers should treat nil as
    # "skipped, a reconcile is already in flight" rather than "no issues
    # found". Falls back to running unlocked (logging a warning) if the
    # SolidQueue semaphore table itself is unreachable, so environments
    # without a live queue database degrade the same way capture_solid_queue
    # already does elsewhere in this class.
    def self.call_locked!(source:, job_id: nil, workflow_id: nil, run_id: nil, work_intent_id: nil, now: Time.current, execute_repairs: false)
      lock_job = ReconcileJob.new(source: source.to_s, job_id: job_id, workflow_id: workflow_id, run_id: run_id, work_intent_id: work_intent_id)
      lock = SemaphoreLock.new(lock_job)

      semaphore_available = true
      locked =
        begin
          lock.acquire
        rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished, NameError => e
          Rails.logger.warn("[WorkEngine::Reconciler] SolidQueue semaphore unavailable (#{e.class}: #{e.message}); running #{source} reconcile without a concurrency lock")
          semaphore_available = false
          nil
        end
      return nil if semaphore_available && !locked
      begin
        call(source: source, job_id: job_id, workflow_id: workflow_id, run_id: run_id, work_intent_id: work_intent_id, now: now, execute_repairs: execute_repairs)
      ensure
        if locked
          begin
            lock.release
          rescue StandardError => e
            Rails.logger.warn("[WorkEngine::Reconciler] failed to release SolidQueue semaphore for #{lock_job.concurrency_key}: #{e.class}: #{e.message}")
          end
        end
      end
    end

    def initialize(source:, job_id: nil, workflow_id: nil, run_id: nil, work_intent_id: nil, now: Time.current, execute_repairs: false,
      skipped_repair_issue_kinds: [])
      @source = source.to_s
      @job_id = job_id
      @workflow_id = workflow_id
      @run_id = run_id
      @work_intent_id = work_intent_id
      @now = now
      @execute_repairs = execute_repairs
      @skipped_repair_issue_kinds = Array(skipped_repair_issue_kinds).map(&:to_s)
    end

    def legal_active_workflows?(job, active, latest: nil)
      return true if active.empty? || job.closed? || %w[queued running landing coding approved].include?(job.state)
      return true if job.failed? && (latest || job.latest_workflow)&.queued? && ReconcileJobStatesJob::Plan.for(job)
      return true if job.failed? && active_repair_workflows?(active)
      # An implemented-state-compatible follow-up leaves an implemented Job
      # implemented on purpose (JobLifecyclePropagation.lifts_job_on_start?).
      return true if job.implemented? && active.all? { |workflow| Workflow::TriggerKind.implemented_state_compatible?(workflow.trigger_kind) }
      return true if active.all? { |workflow| expected_start_blocked_workflow?(job, workflow) }

      false
    end

    def call
      @jobs = scoped_jobs.includes(:repository, :dependencies, :epic).to_a
      @workflows = attach_steps!(scoped_workflows.includes(:job).to_a)
      @work_intents = scoped_work_intents.includes(:work_units).to_a
      @work_units = scoped_work_units.includes(:work_intent, :work_unit_locks, { work_unit_members: :job }, { workflow: :job }, :parent_work_unit).to_a
      @runs = scoped_runs.includes(:job, :step, :provider_session_metadata, :run_failure_classification, :run_diagnostic).to_a
      workflow_steps = @workflows.flat_map(&:steps)
      missing_run_step_ids = @runs.filter_map(&:step_id) - workflow_steps.map(&:id)
      @steps = workflow_steps + (missing_run_step_ids.empty? ? [] : Step.where(id: missing_run_step_ids).to_a)
      @solid_queue = capture_solid_queue

      issues = []
      issues.concat(classify_stalled_classifier_pending_jobs)
      issues.concat(classify_epic_workflow_conflicts)
      issues.concat(classify_closed_jobs_with_active_runtime_work)
      issues.concat(classify_closed_jobs_with_active_work_units)
      issues.concat(classify_closed_jobs_with_requested_work_intents)
      issues.concat(classify_landed_jobs_with_open_source_issues)
      issues.concat(classify_superseded_active_runtime_work)
      issues.concat(classify_terminal_workflows_with_active_descendants)
      issues.concat(classify_active_runs_on_terminal_steps)
      issues.concat(classify_queued_runs)
      issues.concat(classify_queued_graders_starving_failed_collect)
      issues.concat(classify_paused_queues)
      issues.concat(classify_running_runs)
      issues.concat(classify_active_steps_with_terminal_runs)
      issues.concat(classify_unsafe_review_barrier_runs)
      issues.concat(classify_succeeded_review_steps_without_required_repair)
      issues.concat(classify_queued_steps_without_runs)
      issues.concat(classify_reopened_workflows_stranded_by_cleanup)
      issues.concat(classify_workflows)
      issues.concat(classify_waiting_work_intents_with_active_units)
      issues.concat(classify_waiting_work_intents_ready_for_recheck)
      issues.concat(classify_stale_provider_blocked_work_units)
      issues.concat(classify_dispatcher_owned_work_intents_without_active_units)
      issues.concat(classify_requested_work_intents_without_active_units)
      issues.concat(classify_active_work_units_without_workflows)
      issues.concat(classify_succeeded_work_units_with_unsatisfied_intents)
      issues.concat(classify_superseded_work_units_with_uncancelled_intents)
      issues.concat(classify_failed_work_units_with_unfailed_intents)
      issues.concat(classify_active_work_units_with_terminal_workflow_locks)
      issues.concat(classify_terminal_work_units_with_active_locks)
      issues.concat(classify_active_child_work_units_with_terminal_parents)
      issues.concat(classify_stale_auto_retry_workflows)
      issues.concat(classify_job_workflow_drift)
      issues.concat(classify_failed_jobs_with_active_repair_work)
      issues.concat(classify_landing_work_job_state_drift)
      issues.concat(classify_urgent_blocked_landing_slot)
      issues.concat(classify_externally_blocked_landing_slot)
      issues.concat(classify_stranded_landing_job)
      issues.concat(classify_stale_active_merge_trains_without_runtime)
      issues.concat(classify_succeeded_merge_trains_with_failed_members)
      issues.concat(classify_releasable_epic_blocked_jobs)
      issues.concat(classify_checkpoint_backed_blocked_workflows)
      issues.concat(classify_jobs_without_active_runtime_work)
      issues.concat(classify_queued_jobs_cancelled_by_epic_workflow_conflict)
      issues.concat(classify_queued_jobs_cancelled_with_active_start_block)
      issues.concat(classify_queued_jobs_cancelled_without_active_workflow)
      issues.concat(classify_approved_jobs_with_landing_start_blockers)
      issues.concat(classify_approved_jobs_missing_pr)
      issues.concat(classify_implemented_jobs_missing_pr)
      issues.concat(classify_unambiguous_job_state_drift)
      issues.concat(classify_completed_infrastructure_jobs)
      issues.concat(classify_stuck_main_branch_repair_jobs)
      issues.concat(classify_start_blocks)
      issues.concat(classify_main_broken_workflows)
      issues.concat(classify_resource_congestion)
      issues.concat(classify_rate_limits)
      issues.concat(classify_workspace_availability)
      issues.concat(classify_resumable_sessions)
      issues.concat(classify_branch_divergence)
      issues.concat(classify_repeated_failure_circuits)
      issues.concat(classify_stranded_stacked_publications)
      issues.concat(classify_retryable_failures)
      issues.concat(classify_nonretryable_failures)
      issues.concat(classify_cleanup_blockers)
      issues.concat(classify_workspace_prune_risks)
      issues.concat(classify_runaway_protected_jobs)

      result = Result.new(source: source, captured_at: now, snapshot: snapshot, issues: issues, repair_plans: [], repair_executions: [])
      repair_plans = WorkEngine::RepairPlanner.call(result: result, now: now)
      issues = issues.zip(repair_plans).map do |issue, plan|
        next issue unless plan.preconditions.key?("rung_index") || plan.preconditions["operation"] == "wait"
        next issue if issue.safe_to_auto_repair && plan.auto_executable

        issue.with(safe_to_auto_repair: plan.auto_executable, recommended_repair_action: plan.action,
          explanation: plan.reason)
      end
      result = result.with(issues: issues, repair_plans: repair_plans)
      unless execute_repairs?
        WorkEngine::ReconcilerActivity.record_result!(
          source: source,
          job_id: job_id,
          workflow_id: workflow_id,
          run_id: run_id,
          work_intent_id: work_intent_id,
          now: now,
          execute_repairs: false,
          result: result
        )
        return result
      end

      executable_result = result.with(
        issues: issues.reject { |issue| skipped_repair_issue_kinds.include?(issue.kind.to_s) },
        repair_plans: repair_plans.reject { |plan| skipped_repair_issue_kinds.include?(plan.issue_kind) }
      )
      result = result.with(repair_executions: WorkEngine::RepairExecutor.call(result: executable_result, now: now))
      WorkEngine::ReconcilerActivity.record_result!(
        source: source,
        job_id: job_id,
        workflow_id: workflow_id,
        run_id: run_id,
        work_intent_id: work_intent_id,
        now: now,
        execute_repairs: true,
        result: executable_result.with(repair_executions: result.repair_executions)
      )
      result
    rescue StandardError => e
      WorkEngine::ReconcilerActivity.record_failure!(
        source: source,
        job_id: job_id,
        workflow_id: workflow_id,
        run_id: run_id,
        work_intent_id: work_intent_id,
        now: now,
        execute_repairs: execute_repairs?,
        error: e
      )
      raise
    ensure
      Rails.logger.info(
        "[WorkEngine::Reconciler] requested by #{source}" \
        "#{context_description}; issues=#{issues&.size || 0}; execute_repairs=#{execute_repairs?}"
      )
    end

    private

    attr_reader :source, :job_id, :workflow_id, :run_id, :work_intent_id, :now, :jobs, :workflows, :work_intents, :work_units, :runs, :steps, :solid_queue,
      :skipped_repair_issue_kinds

    def execute_repairs?
      @execute_repairs
    end

    def latest_workflow_for_job(job)
      return nil unless job

      @latest_workflow_for_job ||= begin
        job_ids = jobs.map(&:id).compact
        latest_ids_by_job_id = Job.where(id: job_ids)
          .with_latest_workflow_snapshot
          .each_with_object({}) { |snapshot, result| result[snapshot.id] = snapshot.latest_workflow_id }
        # Deliberately no `includes(:steps)`. That preloaded every Step of
        # every Job's latest Workflow in one query, and `has_many :steps`
        # orders by position, which the (workflow_id, position) index cannot
        # serve across an IN list of many workflow ids. So the database sorted
        # the rows it had selected -- rows carrying a JSON details column that
        # grader steps fill with command output -- and answered "Out of sort
        # memory" instead of returning them, failing every reconcile pass and
        # with it all repair work. steps_for_workflow reads the snapshot first
        # and falls back to a single-workflow query the index does serve.
        workflows_by_id = Workflow.where(id: latest_ids_by_job_id.values.compact).index_by(&:id)
        latest_ids_by_job_id.transform_values { |workflow_id| workflows_by_id[workflow_id] }
      end

      @latest_workflow_for_job[job.id]
    end

    # Preloads each Workflow's steps without asking the database to sort them.
    #
    # `has_many :steps` orders by position, and the (workflow_id, position)
    # index cannot serve that across an IN list of many workflow ids, so the
    # database sorted the rows it had selected. A Step carries a JSON details
    # column that grader steps fill with command output, so those rows do not
    # fit a sort buffer sized in kilobytes: MySQL answered "Out of sort
    # memory" instead of returning them and every reconcile pass failed,
    # taking all repair work and the stuck-items watchlist with it.
    #
    # Ordering one workflow's steps is still fine -- workflow_id equality plus
    # that index is served without a sort -- so only the batched load moves
    # its ordering into Ruby. The association is left loaded exactly as a
    # preload would leave it.
    def attach_steps!(workflows)
      Workflows::StepPreloader.attach!(workflows)
    end

    def steps_for_workflow(workflow)
      return [] unless workflow

      @steps_by_workflow_id ||= steps.group_by(&:workflow_id)
      loaded_steps = @steps_by_workflow_id[workflow.id]
      return loaded_steps if loaded_steps

      workflow.steps.to_a
    end

    # Reconcile targets do not all capture the same Run snapshot: a run-scoped
    # pass includes only that Run and failed siblings on its Step. Query active
    # Runs for every scoped Workflow once so these safety guards cannot miss
    # work in flight on another Step while still avoiding per-Workflow queries.
    def active_runs_for_workflow?(workflow)
      @workflow_ids_with_active_runs ||= Run
        .active
        .joins(:step)
        .where(steps: { workflow_id: workflows.map(&:id) })
        .distinct
        .pluck("steps.workflow_id")
        .to_set
      @workflow_ids_with_active_runs.include?(workflow.id)
    end

    def latest_finished_run_at_for_workflow(workflow)
      @latest_finished_run_at_by_workflow_id ||= Run
        .joins(:step)
        .where(steps: { workflow_id: workflows.map(&:id) })
        .where.not(finished_at: nil)
        .group("steps.workflow_id")
        .maximum(:finished_at)
      @latest_finished_run_at_by_workflow_id[workflow.id]
    end

    def scoped_jobs
      if job_id.present?
        Job.where(id: job_id)
      elsif work_intent_id.present?
        WorkIntent.where(id: work_intent_id, scope_type: "job").select(:scope_id).then { |ids| Job.where(id: ids) }
      elsif workflow_id.present?
        Job.where(id: Workflow.where(id: workflow_id).select(:job_id))
      elsif run_id.present?
        Job.where(id: Run.where(id: run_id).select(:job_id))
      else
        active_job_ids = WorkUnits::Ownership.all_active_job_ids.to_a
        landed_issue_job_ids = Job.where(state: "closed", kind: "issue", investigation: false)
          .where(source_issue_closed_at: nil).where.not(issue_number: nil)
          .where("landed_sha IS NOT NULL AND landed_sha != '' OR closure_reason = ?", "pr_merged")
          .select(:id)
        Job.where(id: Job.open_threads.select(:id))
           .or(Job.where(id: active_job_ids))
           .or(Job.where(id: landed_issue_job_ids))
      end
    end

    def scoped_workflows
      if workflow_id.present?
        Workflow.where(id: workflow_id)
      elsif work_intent_id.present?
        Workflow.where(id: WorkUnit.where(work_intent_id: work_intent_id).select(:workflow_id))
      elsif run_id.present?
        Workflow.where(id: Step.where(id: Run.where(id: run_id).select(:step_id)).select(:workflow_id))
      elsif job_id.present?
        active_workflows = Workflow.where(id: WorkUnits::Ownership.active_workflow_ids([ job_id ]).to_a)
        active_job_workflows = active_workflows_for_jobs([ job_id ])
        latest_failed_workflows = latest_failed_workflows_for_jobs([ job_id ])
        latest_blocked_workflows = latest_blocked_workflows_for_jobs([ job_id ])
        unrevalidated_repair_workflows = unrevalidated_failed_repair_workflows_for_jobs([ job_id ])
        stale_auto_retry_workflows = queued_retry_workflows_for_jobs([ job_id ])
        terminal_descendant_workflows = terminal_workflows_with_active_descendants(job_ids: [ job_id ])

        Workflow.where(id: active_workflows.select(:id))
          .or(Workflow.where(id: active_job_workflows.select(:id)))
          .or(Workflow.where(id: latest_failed_workflows.select(:id)))
          .or(Workflow.where(id: latest_blocked_workflows.select(:id)))
          .or(Workflow.where(id: unrevalidated_repair_workflows.select(:id)))
          .or(Workflow.where(id: stale_auto_retry_workflows.select(:id)))
          .or(Workflow.where(id: terminal_descendant_workflows.select(:id)))
      else
        job_ids = jobs.map(&:id)
        active_workflows = Workflow.where(id: WorkUnits::Ownership.active_workflow_ids(job_ids).to_a)
        active_job_workflows = active_workflows_for_jobs(job_ids)
        latest_failed_workflows = latest_failed_workflows_for_jobs(job_ids)
        latest_blocked_workflows = latest_blocked_workflows_for_jobs(job_ids)
        unrevalidated_repair_workflows = unrevalidated_failed_repair_workflows_for_jobs(job_ids)
        stale_auto_retry_workflows = queued_retry_workflows_for_jobs(job_ids)
        terminal_descendant_workflows = terminal_workflows_with_active_descendants

        Workflow.where(id: active_workflows.select(:id))
          .or(Workflow.where(id: active_job_workflows.select(:id)))
          .or(Workflow.where(id: latest_failed_workflows.select(:id)))
          .or(Workflow.where(id: latest_blocked_workflows.select(:id)))
          .or(Workflow.where(id: unrevalidated_repair_workflows.select(:id)))
          .or(Workflow.where(id: stale_auto_retry_workflows.select(:id)))
          .or(Workflow.where(id: terminal_descendant_workflows.select(:id)))
      end
    end

    def active_workflows_for_jobs(job_ids)
      ids = Array(job_ids).compact
      return Workflow.none if ids.empty?

      Workflow.where(job_id: ids, state: %w[queued running])
    end

    def queued_retry_workflows_for_jobs(job_ids)
      ids = Array(job_ids).map(&:to_i).select(&:positive?)
      return Workflow.none if ids.empty?

      workflow_ids = WorkUnits::Ownership.active_workflow_ids(ids, kinds: "retry", states: [ "queued" ]).to_a
      return Workflow.none if workflow_ids.empty?

      Workflow.where(id: workflow_ids)
    end

    def scoped_runs
      if run_id.present?
        step_ids = Run.where(id: run_id).where.not(step_id: nil).select(:step_id)
        Run.where(id: run_id).or(Run.where(step_id: step_ids, state: "failed"))
      elsif workflow_id.present?
        Run.where(step_id: Step.where(workflow_id: workflow_id).select(:id)).where(state: %w[ queued running failed ])
      elsif work_intent_id.present?
        workflow_ids = WorkUnit.where(work_intent_id: work_intent_id).where.not(workflow_id: nil).select(:workflow_id)
        Run.where(step_id: Step.where(workflow_id: workflow_ids).select(:id)).where(state: %w[ queued running failed ])
      else
        Run.where(step_id: Step.where(workflow_id: workflows.map(&:id)).select(:id)).where(state: %w[ queued running failed ])
      end
    end

    def scoped_work_intents
      if workflow_id.present?
        WorkIntent.joins(:work_units).where(work_units: { workflow_id: workflow_id })
      elsif work_intent_id.present?
        WorkIntent.where(id: work_intent_id)
      elsif run_id.present?
        WorkIntent.joins(:work_units).where(work_units: { workflow_id: Step.where(id: Run.where(id: run_id).select(:step_id)).select(:workflow_id) })
      elsif job_id.present?
        direct_intents = WorkIntent.where(scope_type: "job", scope_id: job_id)
        member_intents = WorkIntent
          .joins(work_units: :work_unit_members)
          .where(work_unit_members: { job_id: job_id })
        WorkIntent.where(id: direct_intents.select(:id)).or(WorkIntent.where(id: member_intents.select(:id)))
      else
        WorkIntent.where(state: "waiting")
      end
    end

    def scoped_work_units
      if workflow_id.present?
        WorkUnit.where(workflow_id: workflow_id)
      elsif work_intent_id.present?
        WorkUnit.where(work_intent_id: work_intent_id)
      elsif run_id.present?
        WorkUnit.where(workflow_id: Step.where(id: Run.where(id: run_id).select(:step_id)).select(:workflow_id))
      elsif job_id.present?
        member_unit_ids = WorkUnit
          .joins(:work_unit_members)
          .where(work_unit_members: { job_id: job_id })
          .select(:id)
        workflow_unit_ids = WorkUnit.where(workflow_id: workflows.map(&:id)).select(:id)
        WorkUnit.where(id: member_unit_ids).or(WorkUnit.where(id: workflow_unit_ids))
      else
        active_units = WorkUnit.where(state: WorkUnits::Ownership::ACTIVE_STATES)
        terminal_locked_units = WorkUnit
          .joins(:work_unit_locks)
          .where(state: %w[succeeded failed cancelled blocked], work_unit_locks: { released_at: nil })
        succeeded_unsatisfied_units = WorkUnit
          .joins(:work_intent)
          .where(state: "succeeded", work_intents: { state: %w[requested waiting] })
        superseded_uncancelled_units = WorkUnit
          .joins(:work_intent)
          .where(state: "cancelled", preemption_reason: superseded_work_unit_cancel_reasons, work_intents: { state: %w[requested waiting] })
        failed_unfailed_units = WorkUnit
          .joins(:work_intent)
          .where(state: "failed", work_intents: { state: %w[requested waiting] })
        WorkUnit.where(id: active_units.select(:id))
          .or(WorkUnit.where(id: terminal_locked_units.select(:id)))
          .or(WorkUnit.where(id: succeeded_unsatisfied_units.select(:id)))
          .or(WorkUnit.where(id: superseded_uncancelled_units.select(:id)))
          .or(WorkUnit.where(id: failed_unfailed_units.select(:id)))
      end
    end

    # A Workflow can reach a terminal state while child Steps/Runs are left
    # behind in queued/running. Drive this off active descendants (small sets)
    # instead of scanning every terminal Workflow, so old failed/cancelled
    # Workflows do not keep invisible queued work forever.
    # job_ids: nil scans every active Step/Run system-wide (the periodic
    # full reconcile's job). A job_id-scoped reconcile request (fired on
    # nearly every landing-queue/admission-wakeup/repair event) must not
    # pay for that global scan just to check its own job's workflows, so
    # narrow the Step/Run lookup to that job's workflows first.
    def terminal_workflows_with_active_descendants(job_ids: nil)
      active_steps = Step.where(state: Step::ACTIVE_STATES)
      steps_with_active_runs = Step.where(id: Run.where(state: Run::ACTIVE_STATES).select(:step_id))

      if job_ids
        workflow_ids = Workflow.where(job_id: job_ids).select(:id)
        active_steps = active_steps.where(workflow_id: workflow_ids)
        steps_with_active_runs = steps_with_active_runs.where(workflow_id: workflow_ids)
      end

      Workflow.terminal.where(id: active_steps.select(:workflow_id))
        .or(Workflow.terminal.where(id: steps_with_active_runs.select(:workflow_id)))
    end

    def latest_failed_workflows_for_jobs(job_ids)
      ids = Array(job_ids).compact
      return Workflow.none if ids.empty?

      latest_ids = Job.latest_workflow_refs_for(ids).filter_map do |_job_id, (workflow_id, state)|
        workflow_id if state == "failed"
      end
      Workflow.where(id: latest_ids)
    end

    def latest_blocked_workflows_for_jobs(job_ids)
      ids = Array(job_ids).compact
      return Workflow.none if ids.empty?

      latest_ids = Job.latest_workflow_refs_for(ids).filter_map do |_job_id, (workflow_id, state)|
        workflow_id if state == "blocked"
      end
      Workflow.where(id: latest_ids)
    end

    def unrevalidated_failed_repair_workflows_for_jobs(job_ids)
      ids = Array(job_ids).compact
      return Workflow.none if ids.empty?

      candidates = attach_steps!(
        Workflow
          .where(job_id: ids, state: "failed", trigger_kind: Workflows::ValidationSupersession.active_repair_workflow_trigger_kinds)
          .where(cleaned_up_at: nil)
          .where(id: retryable_failed_repair_workflow_ids)
          .includes(job: :workflows)
          .to_a
      ).select { |workflow| failed_repair_workflow_still_needs_validation?(workflow) }

      Workflow.where(id: candidates.map(&:id))
    end

    def retryable_failed_repair_workflow_ids
      Run.failed
        .joins(:step)
        .left_joins(:run_failure_classification, :run_diagnostic)
        .where(steps: { state: "failed" })
        .where(
          "run_failure_classifications.retryable = :retryable OR " \
          "run_diagnostics.error_class = :connection_error OR " \
          "run_diagnostics.error_message LIKE :connection_message",
          retryable: true,
          connection_error: "ActiveRecord::ConnectionNotEstablished",
          connection_message: "%ActiveRecord::ConnectionNotEstablished%"
        )
        .select("steps.workflow_id")
    end

    # A required grader has already failed, so its grader_collect's verdict
    # is settled -- but collect only runs once every grader it depends on is
    # terminal. A sibling grader that never started (no worker can take it:
    # the only capable one is busy, wedged, or on an incompatible release)
    # then holds a known failure open indefinitely; a production landing
    # bundle sat two hours behind one queued macOS grader after three of its
    # required rspec shards had failed. Cancel the starved graders so collect
    # can fail and the repair loop start.
    def dependencies_cleared_agent_block(workflow)
      return unless workflow.blocked? && workflow.artifact("cannot_proceed").present?

      job = workflow.job
      return unless job && !job.closed? && !job.approved? && !job.landing?
      return unless workflow == latest_workflow_for_job(job)
      # The blocked Workflow's own unit stays active (blocked); only other work defers this.
      return if job.any_active_run?
      return if active_work_units_for_job(job).any? { |unit| unit.workflow_id != workflow.id }

      blocked_at = workflow.finished_at || workflow.updated_at
      added = job.dependencies.select { |dependency| dependency.created_at && dependency.created_at > blocked_at }
      return if added.empty?
      return unless job.dependencies_satisfied_for_execution?

      added
    end

    def classify_queued_graders_starving_failed_collect
      runs.select(&:queued?).filter_map do |run|
        step = run.step
        next unless step&.kind == "grader" && step.queued? && run.started_at.nil?
        next unless older_than?(run.created_at, STARVED_GRADER_AFTER_FAILED_SIBLING)

        workflow = run.workflow
        next unless workflow&.running?

        workflow_steps = steps_for_workflow(workflow)
        collect = workflow_steps.find do |candidate|
          candidate.kind == "grader_collect" && candidate.queued? && candidate.depends_on_step_ids.include?(step.id)
        end
        next unless collect

        graders = workflow_steps.select { |candidate| collect.depends_on_step_ids.include?(candidate.id) }
        failed_required = graders.select { |grader| grader.failed? && grader.details.to_h["required"] }
        next if failed_required.empty?
        next unless graders.reject(&:terminal?).all?(&:queued?)

        issue(
          kind: :queued_grader_starving_failed_collect,
          severity: :error,
          affected_ids: ids_for(run),
          safe_to_auto_repair: true,
          recommended_repair_action: "cancel_starved_grader",
          evidence: run_evidence(run).merge(
            grader_collect_step_id: collect.id,
            failed_required_graders: failed_required.map { |grader| grader.details.to_h["name"] || grader.id },
            age_seconds: seconds_since(run.created_at)
          ),
          explanation: "Grader Run ##{run.id} never started, and its grader_collect Step ##{collect.id} already has " \
                       "#{failed_required.size} failed required grader(s), so waiting on it only delays a known failure."
        )
      end
    end

    def classify_queued_runs
      return [] unless solid_queue[:available]

      runs.select(&:queued?).filter_map do |run|
        next if run.job&.closed?
        next if run.step&.terminal?
        next unless older_than?(run.created_at, ORPHAN_RUN_GRACE_PERIOD)

        sqs = solid_queue_jobs_for_run(run).reject { |sq| failed_before_run_existed?(sq, run) }
        workflow = run.workflow
        next unless workflow&.queued? || workflow&.running?
        next if stale_auto_retry_attempt_for(workflow)
        next if pending_auto_retry_attempt?(workflow, run: run)
        next if run_start_blocked?(run, workflow)

        if sqs.empty?
          issue(
            kind: :queued_run_without_queue_claim,
            severity: :error,
            affected_ids: ids_for(run),
            safe_to_auto_repair: workflow&.running? || workflow&.queued?,
            recommended_repair_action: "reenqueue_run",
            evidence: run_evidence(run).merge(solid_queue_state: "missing", age_seconds: seconds_since(run.created_at)),
            explanation: "Run ##{run.id} is queued but no active SolidQueue RunJob references it."
          )
        elsif host_admission_deferral_budget_exhausted?(run)
          issue(
            kind: :queued_run_host_admission_deferral_budget_exhausted,
            severity: :error,
            affected_ids: ids_for(run).merge(solid_queue_job_ids: sqs.map { |sq| sq[:id] }),
            safe_to_auto_repair: workflow&.running? || workflow&.queued?,
            recommended_repair_action: "reenqueue_run",
            evidence: run_evidence(run).merge(
              solid_queue: sqs,
              solid_queue_state: "host_admission_deferral_budget_exhausted",
              run_host_admission: workflow.artifact("run_host_admission")
            ),
            explanation: "Run ##{run.id} has repeatedly been admitted and deferred by host admission while pinned " \
                         "to workflow storage, so it is no longer making queue progress."
          )
        elsif healthy_reenqueue_loop?(run, sqs)
          issue(
            kind: :queued_run_in_healthy_reenqueue_loop,
            severity: :error,
            affected_ids: ids_for(run).merge(solid_queue_job_ids: sqs.map { |sq| sq[:id] }),
            safe_to_auto_repair: workflow&.running? || workflow&.queued?,
            recommended_repair_action: "reenqueue_run",
            evidence: run_evidence(run).merge(
              solid_queue: sqs,
              solid_queue_state: "healthy_reenqueue_loop",
              run_updated_age_seconds: seconds_since(run.updated_at),
              workflow_updated_age_seconds: seconds_since(workflow.updated_at),
              workflow_worker_hostname: workflow.worker_hostname,
              workflow_worker_storage_key: workflow.worker_storage_key
            ),
            explanation: "Run ##{run.id} is still queued after #{(seconds_since(run.updated_at).to_i / 60.0).round} minutes, " \
                         "but its Workflow keeps being restamped while a healthy RunJob is recreated; clear stale placement affinity before retrying."
          )
        elsif (sq = sqs.find { |candidate| wedged_queue_claim?(candidate) })
          issue(
            kind: :queued_run_with_wedged_queue_claim,
            severity: :error,
            affected_ids: ids_for(run).merge(solid_queue_job_ids: [ sq[:id] ]),
            safe_to_auto_repair: workflow&.running? || workflow&.queued?,
            recommended_repair_action: "reenqueue_run",
            evidence: run_evidence(run).merge(
              solid_queue: sq,
              solid_queue_state: "wedged_claim",
              claim_age_seconds: seconds_since(sq[:claimed_at]),
              claim_process_live: solid_queue_process_live?(sq[:process_id])
            ),
            explanation: "Run ##{run.id} has been queued since its SolidQueue job was claimed " \
                         "#{(seconds_since(sq[:claimed_at]).to_i / 3600.0).round(1)}h ago and never started."
          )
        elsif sqs.none? { |sq| queue_job_can_progress?(sq) } && (sq = sqs.find { |candidate| candidate[:ready] && dead_worker_queue?(candidate[:queue_name]) })
          if grader_collect_cached_failure?(run)
            issue(**grader_collect_cached_failure_issue(run, workflow, sq, "dead_resume_queue"))
          else
            # Every stranded copy, not just the first: a Run enqueued to
            # several worker queues whose workers all died has one ready job
            # per dead queue, and the repair has to clear them all.
            stranded_ids = sqs.select { |candidate| candidate[:ready] && dead_worker_queue?(candidate[:queue_name]) }.map { |candidate| candidate[:id] }
            issue(
              kind: :queued_run_on_dead_resume_queue,
              severity: :error,
              affected_ids: ids_for(run).merge(solid_queue_job_ids: stranded_ids),
              safe_to_auto_repair: workflow&.running? || workflow&.queued?,
              recommended_repair_action: "reenqueue_run",
              evidence: run_evidence(run).merge(solid_queue: sq, solid_queue_state: "dead_resume_queue"),
              explanation: "Run ##{run.id} is queued on an explicit worker/storage queue with no live consumer."
            )
          end
        elsif sqs.none? { |sq| queue_job_can_progress?(sq) } && (sq = sqs.find { |candidate| candidate[:failed] })
          failed_executions = sqs.count { |candidate| candidate[:root_run_id] == run.id && candidate[:failed] }
          if grader_collect_cached_failure?(run)
            issue(**grader_collect_cached_failure_issue(run, workflow, sq, "failed_execution"))
          elsif failed_executions >= REPEATED_QUEUE_EXECUTION_FAILURE_LIMIT
            # Re-enqueueing a Run whose RunJob crashes the same way every time
            # only loops: a worker on an old release crashed one grader Run
            # once a minute for over an hour while a whole landing bundle
            # waited on it. Fail the Run with the crash instead, so the
            # ordinary retry and grader-collect handling take over.
            issue(
              kind: :queued_run_repeated_queue_execution_failure,
              severity: :error,
              affected_ids: ids_for(run).merge(solid_queue_job_ids: [ sq[:id] ]),
              safe_to_auto_repair: workflow&.running? || workflow&.queued?,
              recommended_repair_action: "fail_run_after_repeated_queue_failure",
              evidence: run_evidence(run).merge(solid_queue: sq, solid_queue_state: "failed_execution", failed_executions: failed_executions),
              explanation: "Run ##{run.id}'s RunJob has failed #{failed_executions} times without the Run ever starting."
            )
          else
            issue(
              kind: :queued_run_solid_queue_failed_execution,
              severity: :error,
              affected_ids: ids_for(run).merge(solid_queue_job_ids: [ sq[:id] ]),
              safe_to_auto_repair: workflow&.running? || workflow&.queued?,
              recommended_repair_action: "reenqueue_run",
              evidence: run_evidence(run).merge(solid_queue: sq, solid_queue_state: "failed_execution"),
              explanation: "Run ##{run.id} is queued but its SolidQueue RunJob has a failed execution."
            )
          end
        elsif sqs.none? { |sq| queue_job_can_progress?(sq) } && (sq = sqs.find { |candidate| orphaned_queue_job?(candidate) })
          issue(
            kind: :queued_run_with_orphaned_queue_job,
            severity: :error,
            affected_ids: ids_for(run).merge(solid_queue_job_ids: [ sq[:id] ]),
            safe_to_auto_repair: workflow&.running? || workflow&.queued?,
            recommended_repair_action: "reenqueue_run",
            evidence: run_evidence(run).merge(
              solid_queue: sq,
              solid_queue_state: "orphaned_queue_job",
              age_seconds: seconds_since(run.created_at)
            ),
            explanation: "Run ##{run.id} is queued behind an unfinished SolidQueue job with no execution row, " \
                         "which no worker can ever claim."
          )
        elsif sqs.none? { |sq| queue_job_can_progress?(sq) } && (sq = sqs.find { |candidate| stale_queue_claim?(candidate) })
          issue(
            kind: :queued_run_stale_queue_claim,
            severity: :warning,
            affected_ids: ids_for(run).merge(solid_queue_job_ids: [ sq[:id] ]),
            safe_to_auto_repair: false,
            recommended_repair_action: "check_queue_worker_or_wait",
            check_after: now + RESOURCE_CONGESTION_CHECK_AFTER,
            evidence: run_evidence(run).merge(solid_queue: sq, claim_age_seconds: seconds_since(sq[:claimed_at])),
            explanation: "Run ##{run.id} is still queued behind a stale or unreachable SolidQueue claim."
          )
        end
      end
    end

    def classify_active_runs_on_terminal_steps
      runs.select { |run| run.queued? || run.running? }.filter_map do |run|
        step = run.step
        next unless step&.terminal?

        issue(
          kind: :active_run_on_terminal_step,
          severity: :warning,
          affected_ids: ids_for(run),
          safe_to_auto_repair: run.may_skip?,
          recommended_repair_action: "skip_obsolete_run",
          evidence: run_evidence(run).merge(
            step_state: step.state,
            step_finished_at: step.finished_at&.iso8601
          ),
          explanation: "Run ##{run.id} is #{run.state} on terminal Step ##{step.id}; it is obsolete and should not be re-enqueued."
        )
      end
    end

    def classify_epic_workflow_conflicts
      EpicWorkflowLock.conflicting_active_units(active_runtime_work_units).map do |conflict|
        workflow = conflict.fetch(:workflow)
        keeper = conflict.fetch(:keeper)
        unit = conflict.fetch(:work_unit)
        keeper_unit = conflict.fetch(:keeper_work_unit)
        issue(
          kind: :epic_workflow_conflict,
          severity: workflow.epic_wide? ? :critical : :error,
          affected_ids: ids_for(workflow).merge(
            job_ids: [ workflow.job_id ],
            workflow_ids: [ workflow.id, keeper.id ].uniq,
            epic_ids: [ workflow.job&.epic_id ].compact,
            work_unit_ids: [ unit.id, keeper_unit.id ].compact.uniq
          ),
          safe_to_auto_repair: workflow.may_cancel?,
          recommended_repair_action: "cancel_epic_workflow_conflict",
          evidence: workflow_evidence(workflow).merge(
            epic_id: workflow.job&.epic_id,
            conflicting_work_unit_id: unit.id,
            conflicting_workflow_id: workflow.id,
            conflicting_trigger_kind: workflow.trigger_kind,
            keeper_work_unit_id: keeper_unit.id,
            keeper_workflow_id: keeper.id,
            keeper_trigger_kind: keeper.trigger_kind,
            reason: conflict.fetch(:reason)
          ),
          explanation: "#{workflow.slug} conflicts with active Epic-wide #{keeper.slug}; only one WorkUnit-owned workflow may mutate or run jobs for the Epic at a time."
        )
      end
    end

    def classify_paused_queues
      return [] unless solid_queue[:available]

      paused_queue_names = solid_queue[:pauses].map { |pause| pause[:queue_name] }.compact.uniq
      return [] if paused_queue_names.empty?

      affected_runs = runs.select(&:queued?).reject { |run| run.job&.closed? }.select do |run|
        sq = solid_queue_for_run(run)
        paused_queue_names.include?(sq&.dig(:queue_name)) || sq.nil? && paused_queue_names.include?("runs")
      end
      return [] if affected_runs.empty?

      [
        issue(
          kind: :runs_paused,
          severity: :info,
          affected_ids: {
            run_ids: affected_runs.map(&:id),
            workflow_ids: affected_runs.filter_map(&:workflow_id),
            job_ids: affected_runs.map(&:job_id)
          },
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_resume_queue",
          check_after: now + RESOURCE_CONGESTION_CHECK_AFTER,
          evidence: { paused_queues: paused_queue_names },
          explanation: "Queued Runs are blocked because their SolidQueue queue is paused."
        )
      ]
    end

    def classify_running_runs
      runs.select(&:running?).filter_map do |run|
        next if run.job&.closed?
        next if run.step&.terminal?
        next if authorization_checkpoint_waiting?(run)
        next unless older_than?(run.started_at, ORPHAN_RUN_GRACE_PERIOD)

        sq = solid_queue_for_run(run)
        live_process = running_spawned_process_for(run)
        terminal_process = live_process ? nil : terminal_spawned_process_for(run)
        terminal_orphan_process = orphaned_terminal_process(terminal_process)
        heartbeat_stale = run_stale?(run)
        heartbeat_fresh = fresh_activity?(run.last_heartbeat_at)
        queue_execution_live = solid_queue_execution_live?(run)
        # A grader spawns dozens of processes; one of them ending "orphaned"
        # says nothing about a run whose worker still holds its queue claim
        # and is still heartbeating. Treating it as a dead worker failed
        # healthy graders mid-suite and ran them twice. A worker that really
        # died loses its claim, and a hung one goes heartbeat-stale.
        terminal_orphan_ready = terminal_orphan_process_ready?(terminal_orphan_process) &&
          !(queue_execution_live && !heartbeat_stale)
        last_activity_at = run.last_heartbeat_at || run.started_at
        # An inline-chained Run has no queue job of its own; a live claim on
        # the chain's job is its worker, so it is not detached.
        detached = detached_running_run?(sq, live_process) && !queue_execution_live
        detached_ready = detached && older_than?(last_activity_at, DETACHED_WORKER_EVIDENCE_GRACE)
        non_agentic_no_process = non_agentic_run_without_live_process?(run, live_process)
        non_agentic_no_process_ready = non_agentic_no_process && older_than?(last_activity_at, NON_AGENTIC_NO_PROCESS_GRACE)
        wedged_in_live_worker = queue_execution_live && !live_process &&
          older_than?(last_activity_at, WEDGED_RUNNING_RUN_AFTER)
        repair_ready = terminal_orphan_ready || wedged_in_live_worker || (!heartbeat_fresh && (
          (heartbeat_stale && !live_process && !queue_execution_live) ||
          detached_ready ||
          (non_agentic_no_process_ready && !queue_execution_live)
        ))
        next if !repair_ready && !detached && !terminal_orphan_process && !non_agentic_no_process && (fresh_activity?(run.last_heartbeat_at) || live_process)

        related_spawned_process_ids = spawned_process_ids_for([ run.id ], [ run.workflow_id ].compact)

        issue(
          kind: :running_run_without_live_worker_evidence,
          severity: repair_ready ? :critical : :warning,
          affected_ids: ids_for(run).merge(solid_queue_job_ids: [ sq&.dig(:id) ], spawned_process_ids: related_spawned_process_ids),
          safe_to_auto_repair: repair_ready && run.may_fail?,
          recommended_repair_action: repair_ready ? "fail_run_as_worker_died" : "capture_diagnostics",
          check_after: repair_ready ? nil : check_after_for_running_run(
            heartbeat_stale: heartbeat_stale,
            detached_ready: detached_ready,
            detached: detached,
            non_agentic_no_process: non_agentic_no_process,
            last_activity_at: last_activity_at,
            terminal_orphan_process: terminal_orphan_process
          ),
          evidence: run_evidence(run).merge(
            solid_queue: sq,
            solid_queue_execution_live: queue_execution_live,
            detached_worker_evidence: detached,
            detached_worker_evidence_grace_seconds: DETACHED_WORKER_EVIDENCE_GRACE.to_i,
            non_agentic_without_live_process: non_agentic_no_process,
            non_agentic_no_process_grace_seconds: NON_AGENTIC_NO_PROCESS_GRACE.to_i,
            last_heartbeat_age_seconds: seconds_since(last_activity_at),
            live_spawned_process: live_process&.id,
            terminal_spawned_process: terminal_process&.id,
            terminal_spawned_process_outcome: terminal_process&.outcome,
            terminal_orphan_process_ready: terminal_orphan_ready,
            wedged_in_live_worker: wedged_in_live_worker
          ),
          explanation: "Run ##{run.id} is running without enough evidence of a live worker continuing it."
        )
      end
    end

    def authorization_checkpoint_waiting?(run)
      [ run, run.workflow, run.job ].compact.uniq.any?(&:waiting_for_permission?)
    end

    def classify_active_steps_with_terminal_runs
      steps.select { |step| step.running? || step.queued? }.filter_map do |step|
        next unless step.workflow&.running?

        step_runs = runs_for_step_reconciliation(step)
        next if step_runs.empty?
        next if step_runs.any? { |run| run.queued? || run.running? }
        next if pending_in_place_step_retry?(step)
        next unless step_runs.all?(&:terminal?)

        projection = Steps::StateProjection.for(step, runs: step_runs)
        terminal_run = projection.latest_terminal_run
        next unless terminal_run
        next if step.queued? && reopened_since?(step, terminal_run.finished_at)
        # The review barrier cancelled this queued Step's Run without
        # cascading and holds the Step for the review of the current HEAD:
        # its end dispatches it again (F205), or, with no review in flight,
        # the queued-step repair rematerializes the review (L33).
        next if step.queued? && !Workflows::ImmutableReviewHeadBarrier.satisfied_for?(step)
        # A finishing Run propagates to its Step just after it commits; inside
        # that gap the repair could only race the propagation (F191).
        next if terminal_run.finished_at && !older_than?(terminal_run.finished_at, ORPHAN_RUN_GRACE_PERIOD)

        issue(
          kind: :running_step_with_terminal_runs,
          severity: :error,
          affected_ids: ids_for(step).merge(run_ids: step_runs.map(&:id)),
          safe_to_auto_repair: true,
          recommended_repair_action: "reconcile_step_from_terminal_run",
          evidence: workflow_evidence(step.workflow).merge(
            step_id: step.id,
            step_kind: step.kind,
            step_state: step.state,
            terminal_run_id: terminal_run.id,
            terminal_run_state: terminal_run.state,
            terminal_run_finished_at: terminal_run.finished_at&.iso8601
          ),
          explanation: "Step ##{step.id} is #{step.state} but all of its Runs are terminal, so no worker can advance it."
        )
      end
    end

    # A retry reopens the failed Workflow and requeues the Steps it will run
    # again; until their turn comes they are queued with only the previous
    # attempt's terminal Runs. That is a Step waiting, not a Step stuck.
    # Reconciling one to its old Run's outcome cancelled a retried Job's
    # summarize Step -- and its publication tail -- a minute after an
    # operator's retry, and the Workflow failed again once grading passed.
    def reopened_since?(step, finished_at)
      StateTransition.step_reopened_since?(step, finished_at)
    end

    def classify_succeeded_review_steps_without_required_repair
      steps.select(&:succeeded?).filter_map do |step|
        workflow = step.workflow
        next unless workflow&.running?
        next unless step.loop_id.present?
        # The panel's collect Step decides the loop, exactly as the dispatcher
        # treats it; a fanout read the previous iteration's verdict while its
        # members were still reviewing.
        next if step.review_panel_participant?
        next unless older_than?(step.finished_at || step.updated_at, ORPHAN_RUN_GRACE_PERIOD)

        gate = review_gate_for_step(step)
        next unless gate

        verdict = workflow.artifacts&.dig(gate.fetch(:artifact_key))&.last&.fetch("verdict", nil)
        next if verdict.blank? || gate.fetch(:exit_verdicts).include?(verdict)

        next unless review_loop_node_for(step)
        next if review_loop_successor_materialized?(workflow, step)

        issue(
          kind: :succeeded_review_loop_needs_work_without_repair,
          severity: :critical,
          affected_ids: ids_for(step).merge(run_ids: step.runs.pluck(:id)),
          safe_to_auto_repair: true,
          recommended_repair_action: "resume_review_loop_repair",
          evidence: workflow_evidence(workflow).merge(
            step_id: step.id,
            step_kind: step.kind,
            step_state: step.state,
            step_finished_at: step.finished_at&.iso8601,
            loop_id: step.loop_id,
            iteration: step.iteration,
            verdict: verdict,
            artifact_key: gate.fetch(:artifact_key),
            next_iteration: step.iteration + 1
          ),
          explanation: "Review Step ##{step.id} recorded #{verdict.inspect}, but the required repair iteration was never materialized."
        )
      end
    end

    def classify_unsafe_review_barrier_runs
      runs.select { |run| run.queued? || run.running? }.filter_map do |run|
        step = run.step
        next unless step&.workflow&.running?
        next if Workflows::ImmutableReviewHeadBarrier.satisfied_for?(step)

        started = run.running?
        explanation = if started
          "Run ##{run.id} started before every required review approved the current HEAD; external effects require operator review."
        else
          "Run ##{run.id} is queued before every required review approved the current HEAD and must be cancelled before execution."
        end
        issue(
          kind: started ? :running_run_before_required_review_barrier : :queued_run_before_required_review_barrier,
          severity: started ? :critical : :error,
          affected_ids: ids_for(run),
          safe_to_auto_repair: !started,
          recommended_repair_action: started ? "operator_review_external_mutation" : "cancel_unsafe_review_barrier_run",
          evidence: workflow_evidence(step.workflow).merge(
            run_id: run.id,
            run_state: run.state,
            step_id: step.id,
            step_kind: step.kind,
            barrier_code: "required_review_head_unresolved"
          ),
          explanation: explanation
        )
      end
    end

    # Steps are created with their Workflow, so a Step's own age says nothing
    # about when it became ready. The dispatcher creates the Run moments after
    # the upstream Step finishes; until the upstream has been settled for the
    # grace period too, the reconciler would only race it (and every such
    # resume was skipped as "Step is running, not queued").
    def upstream_handoff_settled?(upstream)
      last_finished = upstream.filter_map(&:finished_at).max
      last_finished.nil? || older_than?(last_finished, ORPHAN_RUN_GRACE_PERIOD)
    end

    def classify_queued_steps_without_runs
      steps.select(&:queued?).filter_map do |step|
        workflow = step.workflow
        next unless workflow&.running?
        next unless older_than?(step.created_at, ORPHAN_RUN_GRACE_PERIOD)
        if step.runs.exists?
          # Reopened for a retry: its own resume gets the same grace a new
          # Step does before the reconciler steps in.
          reopened_at = self.class.reopened_awaiting_run_at(step) || self.class.barrier_held_awaiting_run_at(step)
          next unless reopened_at && older_than?(reopened_at, ORPHAN_RUN_GRACE_PERIOD)
        end

        if (barrier = cancelled_retry_until_barrier_blocking(step))
          next issue(
            kind: :cancelled_retry_until_barrier_blocking_tail,
            severity: :error,
            affected_ids: ids_for(step).merge(step_ids: [ barrier.id, step.id ]),
            safe_to_auto_repair: true,
            recommended_repair_action: "reopen_cancelled_retry_until_barrier",
            evidence: workflow_evidence(workflow).merge(
              step_id: step.id,
              step_kind: step.kind,
              step_position: step.position,
              barrier_step_id: barrier.id,
              barrier_step_kind: barrier.kind,
              barrier_step_state: barrier.state,
              barrier_loop_id: barrier.loop_id,
              barrier_iteration: barrier.iteration,
              age_seconds: seconds_since(step.created_at)
            ),
            explanation: "Step ##{step.id} is queued behind a cancelled retry-until barrier ##{barrier.id}; reopen the barrier so the loop can finish or fail explicitly."
          )
        end

        next unless StepDispatcher.deferred_phase_handoff_ready?(step)
        # A pause, or a gate whose own recheck is still due, holds the next
        # phase on purpose; resuming it can only be refused (classifier/executor
        # agreement, formal/SyrusModel/Agreement.lean `Actionable`).
        # A provider pause blocking the unit is no hold on a Step it does not
        # gate (a started Workflow's non-agentic Step): that Step sat queued
        # behind a day-long low-usage pause with nothing left to wake it.
        next if workflow.work_unit&.deliberate_wait_for?(step)
        # Held by the required-review barrier while the review of the current
        # HEAD runs: its end re-dispatches this Step, and a resume now could
        # only be refused by the barrier.
        next if review_barrier_waiting_on_live_review?(step)
        # Held by a provider routing rule (HoldAdmission): the hold blocks no
        # WorkUnit and its release forces the admission, so a resume could
        # only come back blocked.
        next if provider_routing_holding?(step)
        next if grader_admission_holding?(workflow, step)
        next if retry_backoff_pending?(step)

        previous = step.previous_step
        dependencies = step.depends_on_steps
        next unless upstream_handoff_settled?(dependencies.presence || Array(previous))

        issue(
          kind: :queued_step_without_run,
          severity: :error,
          affected_ids: ids_for(step),
          safe_to_auto_repair: true,
          recommended_repair_action: "resume_queued_step",
          evidence: workflow_evidence(workflow).merge(
            step_id: step.id,
            step_kind: step.kind,
            step_position: step.position,
            previous_step_id: previous&.id,
            previous_step_kind: previous&.kind,
            previous_step_state: previous&.state,
            dependency_step_ids: dependencies.map(&:id),
            dependency_step_states: dependencies.index_by { |dependency| dependency.id.to_s }.transform_values(&:state),
            age_seconds: seconds_since(step.created_at)
          ),
          explanation: "Step ##{step.id} is ready after its upstream handoff settled, but no Run was created for it."
        )
      end
    end

    # Grader fan-out admission releases ready graders only as fleet capacity
    # frees up, re-deciding every RECHECK_DELAY, so a large fan-out
    # legitimately leaves graders queued without Runs for many minutes. That
    # hold is deliberate while the admission keeps deciding: flagging it
    # produced dozens of "no Run was created" errors per pass for workflows
    # that were progressing. A deferral whose last decision has gone stale
    # means the recheck chain stopped, and the reconciler is the net again.
    GRADER_ADMISSION_STALE_AFTER = 5.minutes

    # A Step reopened after a transient provider error waits out a backoff
    # before its rerun (StepDispatcher#retry_step_after_provider_backoff!);
    # resuming it early would only rerun into the same outage.
    def provider_routing_holding?(step)
      StepDispatcher.provider_routing_holding_step?(step)
    end

    def review_barrier_waiting_on_live_review?(step)
      !Workflows::ImmutableReviewHeadBarrier.satisfied_for?(step) &&
        Workflows::ImmutableReviewHeadBarrier.review_in_flight_for_head?(step.workflow)
    end

    def retry_backoff_pending?(step)
      value = step.details.to_h[StepDispatcher::RETRY_NOT_BEFORE_DETAIL]
      return false if value.blank?

      Time.zone.parse(value.to_s)&.future? || false
    rescue ArgumentError
      false
    end

    def grader_admission_holding?(workflow, step)
      return false unless step.kind.in?(%w[grader preflight_grader])

      admission = workflow.artifact("grader_fanout_admission").to_h
      return false if admission["deferred_at"].blank?

      decided_at = Time.zone.parse(admission["decided_at"].to_s)
      decided_at.present? && decided_at > GRADER_ADMISSION_STALE_AFTER.ago
    rescue ArgumentError
      false
    end

    def cancelled_retry_until_barrier_blocking(step)
      return nil if step.loop_id.present?

      barrier_dependencies_for_step(step).filter_map do |dependency|
        next unless retry_until_barrier_step_for_reconciliation?(dependency)

        latest_retry_until_barrier_for_step(step, dependency.loop_id)
      end.find { |barrier| barrier&.cancelled? && barrier.runs.none? }
    end

    def barrier_dependencies_for_step(step)
      step.depends_on_step_ids.any? ? step.depends_on_steps : Array(step.previous_step)
    end

    def latest_retry_until_barrier_for_step(step, loop_id)
      Workflows::StepPreloader
        .sorted(step.workflow.steps.where(loop_id: loop_id).where("position < ?", step.position), descending: true)
        .detect { |candidate| retry_until_barrier_step_for_reconciliation?(candidate) && !candidate.retry_until_barrier_superseded? }
    end

    # When a workflow fails, cleanup cancels its unfinished Steps. Retrying the
    # failed Step reopens the workflow, but a cleanup-cancelled Step that had
    # already started a Run stays cancelled -- and once the retried branch
    # finishes, nothing is left running and nothing dispatches past it. A Job
    # sat "running" that way with its visual-review repair cancelled and every
    # later Step queued. Revive the earliest such Step once the workflow is
    # idle.
    def classify_reopened_workflows_stranded_by_cleanup
      steps.select(&:cancelled?).group_by(&:workflow).filter_map do |workflow, cancelled|
        next unless workflow&.running?

        stranded = cancelled.select { |step| cleanup_cancelled_and_interrupted?(step, workflow) }
        next if stranded.empty?
        next if active_runs_for_workflow?(workflow)

        last_finished = latest_finished_run_at_for_workflow(workflow)
        next unless last_finished.nil? || older_than?(last_finished, ORPHAN_RUN_GRACE_PERIOD)

        step = stranded.min_by { |candidate| [ candidate.position, candidate.id ] }
        issue(
          kind: :reopened_workflow_stranded_by_cleanup,
          severity: :error,
          affected_ids: ids_for(step),
          safe_to_auto_repair: true,
          recommended_repair_action: "revive_cleanup_cancelled_step",
          evidence: workflow_evidence(workflow).merge(
            step_id: step.id,
            step_kind: step.kind,
            step_position: step.position,
            stranded_step_ids: stranded.map(&:id)
          ),
          explanation: "Workflow ##{workflow.id} is running with nothing in flight, but Step ##{step.id} (#{step.kind}) " \
                       "is still cancelled from the cleanup of its earlier failure."
        )
      end
    end

    # The dispatcher finishes a Workflow just after its last Run commits. A
    # Workflow started hours ago was otherwise flagged inside that gap, and the
    # repair raced the dispatcher to finish it. Nothing is stranded until the
    # last Run has also been finished for the grace period.
    def last_run_settled?(workflow)
      last_finished = latest_finished_run_at_for_workflow(workflow)
      last_finished.nil? || older_than?(last_finished, ORPHAN_RUN_GRACE_PERIOD)
    end

    # A Step of a grade loop a manual restart superseded stays cancelled: the
    # restart replaced that loop, and reviving it would rerun it beside the
    # new one.
    def cleanup_cancelled_and_interrupted?(step, workflow)
      details = step.details.to_h
      !step.superseded_retry_until_failure? &&
        step.terminal_workflow_cleanup_cancelled? &&
        details["cancelled_workflow_id"] == workflow.id &&
        step.runs.none? { |run| run.queued? || run.running? || run.succeeded? }
    end

    def classify_terminal_workflows_with_active_descendants
      workflows.select(&:terminal?).filter_map do |workflow|
        # A failed Workflow's queued tail is kept for Retry-from-failed-step.
        active_step_ids = workflow.stale_terminal_steps.pluck(:id)
        active_run_ids = workflow.runs.active.pluck(:id)
        next if active_step_ids.empty? && active_run_ids.empty?

        issue(
          kind: :cleanup_blocked_by_active_descendants,
          severity: :warning,
          affected_ids: ids_for(workflow).merge(step_ids: active_step_ids, run_ids: active_run_ids),
          safe_to_auto_repair: true,
          recommended_repair_action: "cancel_terminal_workflow_active_descendants",
          evidence: workflow_evidence(workflow).merge(
            active_step_ids: active_step_ids,
            active_run_ids: active_run_ids
          ),
          explanation: "Workflow ##{workflow.id} is terminal but still has queued/running descendants; cancel the stale descendants so the terminal workflow is internally consistent."
        )
      end
    end

    def classify_workflows
      workflows.filter_map do |workflow|
        # An agent that cannot proceed for want of a prerequisite is answered
        # by making the prerequisite a dependency. Once every dependency added
        # after the block is satisfied, the blocker is gone: retry rather than
        # leave the Workflow waiting for an operator who already acted.
        if (cleared = dependencies_cleared_agent_block(workflow))
          next issue(
            kind: :agent_blocked_workflow_dependencies_satisfied,
            severity: :warning,
            affected_ids: ids_for(workflow),
            safe_to_auto_repair: true,
            recommended_repair_action: "retry_agent_blocked_workflow",
            evidence: workflow_evidence(workflow).merge(
              cannot_proceed: workflow.artifact("cannot_proceed"),
              satisfied_dependency_job_ids: cleared.map(&:depends_on_job_id).compact
            ),
            explanation: "Workflow ##{workflow.id} is blocked by an agent cannot-proceed report, and every dependency " \
                         "added to its Job since then is now satisfied."
          )
        end

        if workflow.blocked? && workflow.artifact("cannot_proceed").present? &&
            older_than?(workflow.finished_at || workflow.updated_at, STALE_AGENT_BLOCKED_WORKFLOW_THRESHOLD)
          next issue(
            kind: :stale_agent_blocked_workflow,
            severity: :error,
            affected_ids: ids_for(workflow),
            safe_to_auto_repair: false,
            recommended_repair_action: "retry_agent_blocked_workflow_or_file_fix",
            evidence: workflow_evidence(workflow).merge(
              cannot_proceed: workflow.artifact("cannot_proceed"),
              stale_threshold_seconds: STALE_AGENT_BLOCKED_WORKFLOW_THRESHOLD.to_i
            ),
            explanation: "Workflow ##{workflow.id} has remained blocked after an agent cannot-proceed report beyond the configured threshold; retry it after correcting the blocker or file the suggested fix Job."
          )
        end

        # The grace period spares a Workflow whose first Run is about to be
        # created. A CI repair whose recorded start block is already moot is
        # not about to start, and holding it only holds its Job's own work.
        if workflow.queued? && queued_without_first_run?(workflow) &&
            (older_than?(workflow.created_at, ORPHAN_RUN_GRACE_PERIOD) || superseded_ci_repair_start_block?(workflow))
          if landing_start_blocked_workflow?(workflow)
            reason = start_block_reason(workflow)
            check_after = start_block_next_check_at(workflow)
            wait_for_retry = check_after.present? && check_after.future?
            main_repair_job = eligible_main_repair_job_for_blocked_landing(workflow)
            repair_action = if main_repair_job
              "release_landing_slot_for_main_repair"
            elsif wait_for_retry
              "wait_for_landing_start_block_to_clear"
            else
              "start_workflow"
            end
            next issue(
              kind: :landing_start_blocked,
              severity: wait_for_retry && !main_repair_job ? :info : :warning,
              affected_ids: ids_for(workflow),
              safe_to_auto_repair: main_repair_job.present? || !wait_for_retry,
              recommended_repair_action: repair_action,
              check_after: main_repair_job ? nil : check_after,
              evidence: workflow_evidence(workflow).merge(
                first_step_id: workflow.first_step&.id,
                start_blocked_reason: reason,
                start_blocked_details: start_block_details(workflow),
                landing_failure_reason: workflow.failure_reason.presence || workflow.artifact("failure_reason"),
                main_repair_job_id: main_repair_job&.id,
                main_repair_job_slug: main_repair_job&.slug,
                landing_queue_entry: landing_queue_evidence(workflow.job)
              ),
              explanation: "Landing Workflow ##{workflow.id} is queued with no first Run because start is intentionally blocked: #{reason}."
            )
          end

          if stale_dependency_start_block?(workflow)
            next issue(
              kind: :stale_dependency_start_block,
              severity: :error,
              affected_ids: ids_for(workflow),
              safe_to_auto_repair: workflow.job.open?,
              recommended_repair_action: "clear_stale_start_block_and_start_workflow",
              evidence: workflow_evidence(workflow).merge(
                first_step_id: workflow.first_step&.id,
                start_blocked_reason: start_block_reason(workflow),
                execution_dependencies_satisfied: workflow.job.dependencies_satisfied_for_execution?,
                unsatisfied_dependencies: workflow.job.unsatisfied_dependencies.map(&:id)
              ),
              explanation: "Workflow ##{workflow.id} has a stale dependency start block, but current dependencies are ready for execution."
            )
          end

          ci_repair_base_superseded = superseded_ci_repair_start_block?(workflow)
          start_hold = StepDispatcher.start_hold_reason(workflow)
          blocked_before_start = start_blocked?(workflow) || start_hold.present?
          issue(
            kind: :queued_workflow_without_first_run,
            severity: blocked_before_start && !ci_repair_base_superseded ? :info : :error,
            affected_ids: ids_for(workflow),
            safe_to_auto_repair: workflow.job.open? && (!blocked_before_start || ci_repair_base_superseded),
            recommended_repair_action: if ci_repair_base_superseded
              "cancel_superseded_ci_repair"
                                       elsif blocked_before_start
              "wait_for_start_block_to_clear"
                                       else
              "start_workflow"
                                       end,
            check_after: ci_repair_base_superseded ? nil : start_block_next_check_at(workflow),
            evidence: workflow_evidence(workflow).merge(
              first_step_id: workflow.first_step&.id,
              start_blocked_reason: start_block_reason(workflow),
              start_blocked_details: start_block_details(workflow),
              start_hold: start_hold,
              ci_repair_base_sha: ci_repair_start_block_base_sha(workflow),
              ci_repair_block_kind: ci_repair_start_block_kind(workflow),
              ci_repair_current_base_sha: workflow.job && WorkUnits::Gates::CiRepairSafety.current_base_sha_for(workflow.job)
            ),
            explanation: "Workflow ##{workflow.id} is queued and its first Step has no Run."
          )
        elsif workflow.queued? && (failed_step = orphaned_failed_step(workflow))
          repair_action = failed_step_repair_action(failed_step)
          issue(
            kind: :queued_workflow_with_failed_step,
            severity: :error,
            affected_ids: ids_for(workflow).merge(step_ids: [ failed_step.id ], run_ids: failed_step.runs.where(state: "failed").pluck(:id)),
            safe_to_auto_repair: true,
            recommended_repair_action: repair_action,
            evidence: workflow_evidence(workflow).merge(
              failed_step_id: failed_step.id,
              failed_step_kind: failed_step.kind,
              failed_step_finished_at: failed_step.finished_at&.iso8601,
              failed_step_loop_id: failed_step.loop_id,
              failed_step_iteration: failed_step.iteration,
              loop_iteration_budget_remaining: repair_action == "continue_loop_iteration_from_failed_step",
              step_states: workflow.steps.pluck(:id, :kind, :state)
            ),
            explanation: "Workflow ##{workflow.id} is still queued even though Step ##{failed_step.id} has failed."
          )
        elsif workflow.running? && older_than?(workflow.started_at, ORPHAN_RUN_GRACE_PERIOD) && !workflow_has_active_descendants?(workflow) &&
            last_run_settled?(workflow) && !AutoRetryAttempt.pending_in_place_step_retry_in?(workflow) &&
            !self.class.step_awaiting_reopened_run?(workflow)
          issue(
            kind: :running_workflow_without_active_descendants,
            severity: :error,
            affected_ids: ids_for(workflow),
            safe_to_auto_repair: true,
            recommended_repair_action: "finish_workflow_from_terminal_descendants",
            evidence: workflow_evidence(workflow).merge(step_states: workflow.steps.pluck(:id, :kind, :state)),
            explanation: "Workflow ##{workflow.id} is running but has no queued or running Steps/Runs."
          )
        elsif workflow.running? && (failed_step = orphaned_failed_step(workflow))
          repair_action = failed_step_repair_action(failed_step)
          issue(
            kind: :running_workflow_with_failed_step,
            severity: :error,
            affected_ids: ids_for(workflow).merge(step_ids: [ failed_step.id ], run_ids: failed_step.runs.where(state: "failed").pluck(:id)),
            safe_to_auto_repair: true,
            recommended_repair_action: repair_action,
            evidence: workflow_evidence(workflow).merge(
              failed_step_id: failed_step.id,
              failed_step_kind: failed_step.kind,
              failed_step_finished_at: failed_step.finished_at&.iso8601,
              failed_step_loop_id: failed_step.loop_id,
              failed_step_iteration: failed_step.iteration,
              loop_iteration_budget_remaining: repair_action == "continue_loop_iteration_from_failed_step",
              step_states: workflow.steps.pluck(:id, :kind, :state)
            ),
            explanation: "Workflow ##{workflow.id} is still running even though Step ##{failed_step.id} has failed."
          )
        end
      end
    end

    def classify_stale_auto_retry_workflows
      workflows.filter_map do |workflow|
        attempt = stale_auto_retry_attempt_for(workflow)
        source = attempt&.workflow
        next unless source

        issue(
          kind: :stale_auto_retry_workflow,
          severity: :warning,
          affected_ids: ids_for(workflow).merge(job_ids: [ workflow.job_id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "cancel_stale_auto_retry_workflow",
          evidence: workflow_evidence(workflow).merge(
            auto_retry_attempt_id: attempt.id,
            source_workflow_id: source.id,
            source_workflow_state: source.state,
            source_branch_divergence_recovery: source.artifact("branch_divergence_recovery"),
            job_state: workflow.job.state
          ),
          explanation: "Workflow ##{workflow.id} is an auto-retry for Workflow ##{source.id}, but that source failure was already superseded."
        )
      end
    end

    def classify_terminal_work_units_with_active_locks
      work_units.select(&:terminal?).filter_map do |unit|
        active_locks = unit.work_unit_locks.select(&:active?)
        next if active_locks.empty?

        issue(
          kind: :terminal_work_unit_active_locks,
          severity: :error,
          affected_ids: ids_for(unit),
          safe_to_auto_repair: true,
          recommended_repair_action: "release_terminal_work_unit_locks",
          evidence: {
            work_unit_id: unit.id,
            work_unit_state: unit.state,
            workflow_id: unit.workflow_id,
            active_lock_ids: active_locks.map(&:id),
            active_lock_keys: active_locks.map(&:lock_key)
          },
          explanation: "Terminal WorkUnit ##{unit.id} still owns active locks; terminal units must release locks so future work can proceed."
        )
      end
    end

    def classify_active_work_units_with_terminal_workflow_locks
      work_units.select(&:active?).filter_map do |unit|
        workflow = unit.workflow
        next unless workflow&.terminal?
        next if blocked_workflow_holds_its_job?(workflow)
        next if active_runs_for_workflow?(workflow)
        active_locks = unit.work_unit_locks.select(&:active?)
        next if active_locks.empty?

        issue(
          kind: :active_work_unit_terminal_workflow_locks,
          severity: :error,
          affected_ids: ids_for(unit).merge(workflow_ids: [ workflow.id ], lock_ids: active_locks.map(&:id)),
          safe_to_auto_repair: false,
          recommended_repair_action: "retire_terminal_work_unit",
          evidence: {
            work_unit_id: unit.id,
            work_unit_state: unit.state,
            workflow_id: workflow.id,
            workflow_state: workflow.state,
            active_lock_ids: active_locks.map(&:id),
            active_lock_keys: active_locks.map(&:lock_key)
          },
          explanation: "Active WorkUnit ##{unit.id} belongs to terminal Workflow ##{workflow.id} and still owns locks; retire the stale WorkUnit without changing the terminal Workflow or Job."
        )
      end
    end

    def classify_waiting_work_intents_ready_for_recheck
      work_intents.select(&:waiting?).filter_map do |intent|
        next unless intent_gates_pass?(intent)
        # An intent that already has an active unit is
        # waiting_work_intent_with_active_unit's to clear. Flagging it here too
        # planned two repairs for one intent, and whichever ran second was
        # always skipped as "not waiting".
        next if active_work_unit_ids_for_intent(intent).any?

        issue(
          kind: :waiting_work_intent_ready_for_recheck,
          severity: :warning,
          affected_ids: ids_for(intent),
          safe_to_auto_repair: true,
          recommended_repair_action: "recheck_waiting_work_intent",
          evidence: {
            work_intent_id: intent.id,
            work_intent_kind: intent.kind,
            work_intent_state: intent.state,
            wait_reason: intent.wait_reason,
            wait_until: intent.wait_until&.iso8601,
            wait_details: intent.wait_details
          },
          explanation: "WorkIntent ##{intent.id} is waiting for #{intent.wait_reason}, but its current gates pass and the wait can be cleared."
        )
      end
    end

    def classify_waiting_work_intents_with_active_units
      work_intents.select(&:waiting?).filter_map do |intent|
        active_unit_ids = active_work_unit_ids_for_intent(intent)
        next if active_unit_ids.empty?
        # A wait whose gates still fail is justified even with an active unit:
        # JobWakeup parks a dependent Job's intent on its dependency while the
        # queued Workflow's unit exists. Clearing it would only be undone by the
        # next wakeup, forever. Only a stale wait is abnormal.
        next unless intent_gates_pass?(intent)

        issue(
          kind: :waiting_work_intent_with_active_unit,
          severity: :warning,
          affected_ids: ids_for(intent).merge(work_unit_ids: active_unit_ids),
          safe_to_auto_repair: true,
          recommended_repair_action: "clear_waiting_work_intent_active_unit",
          evidence: {
            work_intent_id: intent.id,
            work_intent_kind: intent.kind,
            work_intent_state: intent.state,
            wait_reason: intent.wait_reason,
            wait_until: intent.wait_until&.iso8601,
            wait_details: intent.wait_details,
            active_work_unit_ids: active_unit_ids
          },
          explanation: "WorkIntent ##{intent.id} is still waiting for #{intent.wait_reason}, but active WorkUnits already exist for it."
        )
      end
    end

    def classify_stale_provider_blocked_work_units
      work_units.select { |unit| WorkUnits::StaleProviderRelauncher.stale?(unit) }.map do |unit|
        workflow = unit.workflow
        desired_provider = WorkUnits::StaleProviderRelauncher.new(unit).desired_provider

        issue(
          kind: :stale_provider_blocked_work_unit,
          severity: :warning,
          affected_ids: ids_for(unit).merge(workflow_ids: [ workflow.id ], job_ids: [ workflow.job_id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "relaunch_stale_provider_blocked_work_unit",
          evidence: workflow_evidence(workflow).merge(
            previous_provider: workflow.agent_provider,
            desired_provider: desired_provider,
            blocked_reason: unit.blocked_reason,
            blocked_until: unit.blocked_until&.iso8601
          ),
          explanation: "#{unit.slug} is blocked on #{workflow.agent_provider}, but #{workflow.job.slug} now resolves to #{desired_provider}."
        )
      end
    end

    def classify_requested_work_intents_without_active_units
      return [] unless work_intent_id.present?

      work_intents.select(&:requested?).filter_map do |intent|
        next if execute_repairs? && WorkIntents::Fulfillment.fulfill_if_already_satisfied!(intent)
        next if WorkIntents::Fulfillment.already_fulfilled?(intent)
        next unless intent.definition.generic_intent_start_allowed?
        next if cancelled_start_block_workflow_for_intent(intent)

        relaunchability = work_intent_relaunchability(intent)
        next unless relaunchability.relaunchable?
        next unless intent_gates_pass?(intent)

        active_unit_ids = active_work_unit_ids_for_intent(intent)
        next if active_unit_ids.any?

        issue(
          kind: :requested_work_intent_without_active_unit,
          severity: :warning,
          affected_ids: ids_for(intent),
          safe_to_auto_repair: true,
          recommended_repair_action: "launch_requested_work_intent",
          evidence: {
            work_intent_id: intent.id,
            work_intent_kind: intent.kind,
            work_intent_state: intent.state,
            scope_type: intent.scope_type,
            scope_id: intent.scope_id,
            representative_job_id: relaunchability.representative_job_id,
            member_job_ids: relaunchability.member_job_ids,
            active_work_unit_ids: active_unit_ids,
            terminal_work_unit_ids: terminal_work_unit_ids_for_intent(intent)
          },
          explanation: "WorkIntent ##{intent.id} is requested and ready, but has no active WorkUnit."
        )
      end
    end

    def classify_dispatcher_owned_work_intents_without_active_units
      return [] unless work_intent_id.present?

      work_intents.select(&:requested?).filter_map do |intent|
        next if intent.definition.generic_intent_start_allowed?
        next if cancelled_start_block_workflow_for_intent(intent)

        relaunchability = work_intent_relaunchability(intent)
        next unless relaunchability.relaunchable?
        next unless intent_gates_pass?(intent)

        active_unit_ids = active_work_unit_ids_for_intent(intent)
        next if active_unit_ids.any?

        issue(
          kind: :dispatcher_owned_work_intent_without_active_unit,
          severity: :warning,
          affected_ids: ids_for(intent),
          safe_to_auto_repair: true,
          recommended_repair_action: "wake_dispatcher_for_requested_work_intent",
          evidence: {
            work_intent_id: intent.id,
            work_intent_kind: intent.kind,
            work_intent_state: intent.state,
            dispatcher: dispatcher_for_intent(intent),
            scope_type: intent.scope_type,
            scope_id: intent.scope_id,
            representative_job_id: relaunchability.representative_job_id,
            member_job_ids: relaunchability.member_job_ids,
            active_work_unit_ids: active_unit_ids,
            terminal_work_unit_ids: terminal_work_unit_ids_for_intent(intent)
          },
          explanation: "WorkIntent ##{intent.id} is requested and ready, but its #{intent.kind} definition must be relaunched by its domain dispatcher."
        )
      end
    end

    WorkIntentRelaunchability = Data.define(:representative_job_id, :member_job_ids) do
      def relaunchable? = representative_job_id.present?
    end

    def work_intent_relaunchability(intent)
      if intent.scope_type == "job" && intent.scope_id.present?
        return WorkIntentRelaunchability.new(representative_job_id: intent.scope_id, member_job_ids: [ intent.scope_id ])
      end

      latest_unit = work_units_for_intent(intent).max_by { |unit| [ unit.created_at || Time.zone.at(0), unit.id || 0 ] }
      workflow = latest_unit&.workflow
      members = latest_unit&.work_unit_members&.sort_by(&:id)&.map(&:job_id)&.compact || []
      representative_job_id = workflow&.job_id || members.last
      WorkIntentRelaunchability.new(representative_job_id: representative_job_id, member_job_ids: members)
    end

    def intent_gates_pass?(intent)
      intent.definition.intent_gates.all? { |gate| gate.call(intent).pass? }
    rescue WorkDefinitions::UnknownKind
      false
    end

    def dispatcher_for_intent(intent)
      intent.definition.landing_lock? ? "landing_queue" : "unknown"
    rescue WorkDefinitions::UnknownKind
      "unknown"
    end

    def classify_active_work_units_without_workflows
      work_units.select(&:active?).filter_map do |unit|
        next if unit.workflow_id.present?
        next if closed_job_scoped_unit?(unit)
        next if workflowless_unit_in_progress?(unit)

        issue(
          kind: :active_work_unit_without_workflow,
          severity: :error,
          affected_ids: ids_for(unit),
          safe_to_auto_repair: true,
          recommended_repair_action: "cancel_active_work_unit_without_workflow",
          evidence: {
            work_unit_id: unit.id,
            work_unit_state: unit.state,
            work_intent_id: unit.work_intent_id,
            active_lock_ids: unit.work_unit_locks.select(&:active?).map(&:id),
            active_lock_keys: unit.work_unit_locks.select(&:active?).map(&:lock_key)
          },
          explanation: "Active WorkUnit ##{unit.id} has no Workflow, so it cannot execute but may still own locks."
        )
      end
    end

    def classify_succeeded_work_units_with_unsatisfied_intents
      work_units.select(&:succeeded?).filter_map do |unit|
        intent = unit.work_intent
        next unless intent&.requested? || intent&.waiting?
        next if closed_job_scoped_intent?(intent)
        next unless intent.settled_by?(unit)

        active_sibling_ids = active_work_unit_ids_for_intent(intent, excluding: unit)
        next if active_sibling_ids.any?

        issue(
          kind: :succeeded_work_unit_unsatisfied_intent,
          severity: :error,
          affected_ids: ids_for(unit).merge(work_intent_ids: [ intent.id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "satisfy_work_intent_from_succeeded_work_unit",
          evidence: {
            work_unit_id: unit.id,
            work_unit_state: unit.state,
            workflow_id: unit.workflow_id,
            work_intent_id: intent.id,
            work_intent_kind: intent.kind,
            work_intent_state: intent.state,
            work_intent_wait_reason: intent.wait_reason
          },
          explanation: "Succeeded WorkUnit ##{unit.id} completed WorkIntent ##{intent.id}, but the intent is still #{intent.state}."
        )
      end
    end

    def classify_superseded_work_units_with_uncancelled_intents
      work_units
        .select(&:cancelled?)
        .select { |unit| superseded_work_unit_cancel_reasons.include?(unit.preemption_reason.to_s) }
        .filter_map do |unit|
          intent = unit.work_intent
          next unless intent&.requested? || intent&.waiting?
          next if closed_job_scoped_intent?(intent)
          next unless intent.settled_by?(unit)

          active_sibling_ids = active_work_unit_ids_for_intent(intent, excluding: unit)
          next if active_sibling_ids.any?

          issue(
            kind: :superseded_work_unit_uncancelled_intent,
            severity: :error,
            affected_ids: ids_for(unit).merge(work_intent_ids: [ intent.id ]),
            safe_to_auto_repair: true,
            recommended_repair_action: "cancel_work_intent_from_superseded_work_unit",
            evidence: {
              work_unit_id: unit.id,
              work_unit_state: unit.state,
              workflow_id: unit.workflow_id,
              work_intent_id: intent.id,
              work_intent_kind: intent.kind,
              work_intent_state: intent.state,
              preemption_reason: unit.preemption_reason
            },
            explanation: "Cancelled WorkUnit ##{unit.id} was superseded, but WorkIntent ##{intent.id} is still #{intent.state}."
          )
        end
    end

    def classify_failed_work_units_with_unfailed_intents
      work_units.select(&:failed?).filter_map do |unit|
        intent = unit.work_intent
        next unless intent&.requested? || intent&.waiting?
        next if closed_job_scoped_intent?(intent)
        next unless intent.settled_by?(unit)

        active_sibling_ids = active_work_unit_ids_for_intent(intent, excluding: unit)
        next if active_sibling_ids.any?

        issue(
          kind: :failed_work_unit_unfailed_intent,
          severity: :error,
          affected_ids: ids_for(unit).merge(work_intent_ids: [ intent.id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "fail_work_intent_from_failed_work_unit",
          evidence: {
            work_unit_id: unit.id,
            work_unit_state: unit.state,
            workflow_id: unit.workflow_id,
            work_intent_id: intent.id,
            work_intent_kind: intent.kind,
            work_intent_state: intent.state,
            work_intent_wait_reason: intent.wait_reason
          },
          explanation: "Failed WorkUnit ##{unit.id} exhausted WorkIntent ##{intent.id}, but the intent is still #{intent.state}."
        )
      end
    end

    def classify_active_child_work_units_with_terminal_parents
      active_children_by_parent = work_units
        .select(&:active?)
        .select { |unit| unit.parent_work_unit&.terminal? }
        .reject { |unit| validation_prefetch_of_landed_parent?(unit) }
        .group_by(&:parent_work_unit)

      active_children_by_parent.map do |parent, children|
        issue(
          kind: :terminal_work_unit_active_children,
          severity: :error,
          affected_ids: ids_for(parent).merge(work_unit_ids: [ parent.id, *children.map(&:id) ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "cancel_terminal_work_unit_active_children",
          evidence: {
            parent_work_unit_id: parent.id,
            parent_work_unit_state: parent.state,
            child_work_unit_ids: children.map(&:id),
            child_work_unit_states: children.map { |child| [ child.id, child.kind, child.state, child.workflow_id ] }
          },
          explanation: "Terminal WorkUnit ##{parent.id} still has active child WorkUnits; terminal parents cannot keep descendant runtime work alive."
        )
      end
    end

    # LandingValidationPrefetcher starts these to validate the NEXT landing on
    # top of this landing's result, for LandingValidationCache to reuse; a
    # parent that landed is exactly when they pay off, so they may outlive it.
    # A failed or cancelled parent's base never landed, so its prefetches are
    # still cancelled.
    def validation_prefetch_of_landed_parent?(unit)
      WorkUnits::OrphanedChildCancellation.landed_parent_prefetch?(unit.parent_work_unit, unit)
    end

    def active_work_unit_ids_for_intent(intent, excluding: nil)
      active_states = WorkIntents::TerminalUnitSync::ACTIVE_UNIT_STATES
      work_units_for_intent(intent)
        .select { |unit| unit.state.in?(active_states) }
        .reject { |unit| excluding && unit.id == excluding.id }
        .map(&:id)
    end

    def terminal_work_unit_ids_for_intent(intent)
      work_units_for_intent(intent).select(&:terminal?).map(&:id)
    end

    def member_job_ids_for_intent(intent)
      work_units_for_intent(intent)
        .flat_map { |unit| unit.work_unit_members.map(&:job_id) }
        .compact
        .uniq
    end

    def work_units_for_intent(intent)
      @work_units_by_intent_id ||= work_units.group_by(&:work_intent_id)
      @work_units_by_intent_id[intent.id] || []
    end

    def superseded_work_unit_cancel_reasons
      WorkIntents::TerminalUnitSync::SUPERSEDING_CANCEL_REASONS
    end

    def stale_auto_retry_attempt_for(workflow)
      return nil unless retry_workflow_attempt?(workflow) && workflow.queued?

      @stale_auto_retry_attempts ||= {}
      return @stale_auto_retry_attempts[workflow.id] if @stale_auto_retry_attempts.key?(workflow.id)

      attempt_id = workflow.artifact("auto_retry_attempt_id")
      attempt = AutoRetryAttempt.includes(:workflow).find_by(id: attempt_id) if attempt_id.present?
      source = attempt&.workflow
      @stale_auto_retry_attempts[workflow.id] =
        if source_auto_retry_superseded?(workflow.job, source)
          attempt
        end
    end

    # The same rule AutoRetryJob applies before launching the retry.
    def source_auto_retry_superseded?(job, source)
      return false unless job && source

      Workflows::AutoRetrySupersession.superseded?(source)
    end

    # A pending AutoRetryAttempt already owns recovery for this workflow (it
    # will schedule a fresh Run via AutoRetryJob once it fires), so a queued
    # Run that lost its claim in the meantime should not also be repaired by
    # reenqueue_run — racing the two paths is what turned a single grader
    # failure into a production run storm.
    def pending_auto_retry_attempt?(workflow, run:)
      workflow.present? && workflow.auto_retry_attempts.pending.where(run_id: [ nil, run.id ]).exists?
    end

    # queued_run_without_queue_claim (the Run never had a queue claim at all)
    # is the one case desired behavior still allows: the Run has not executed
    # yet, so it must run once to progress the retry-until loop
    # deterministically. Once a claim/attempt already happened (dead resume
    # queue, failed SolidQueue execution) and the required grader conclusion
    # is already cached failed for the exact commit + fingerprint this
    # workflow is at, re-enqueueing would just replay a known outcome.
    def grader_collect_cached_failure?(run)
      run.step&.kind == "grader_collect" && GraderConclusionCache.failed_for_workflow?(run.workflow)
    end

    def grader_collect_cached_failure_issue(run, workflow, sq, solid_queue_state)
      {
        kind: :queued_grader_collect_cached_failure,
        severity: :warning,
        affected_ids: ids_for(run).merge(solid_queue_job_ids: [ sq[:id] ]),
        safe_to_auto_repair: true,
        recommended_repair_action: "mark_cached_grader_collect_failed",
        evidence: run_evidence(run).merge(
          solid_queue: sq,
          solid_queue_state: solid_queue_state,
          grade_plan_head_sha: workflow.artifact(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY),
          grade_plan_fingerprint: workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY)
        ),
        explanation: "Run ##{run.id} is a queued grader_collect Run that already lost a queue claim, but the required grader conclusion is already cached failed for the current commit; mark the collect failed so the retry-until loop can exhaust or append the next repair iteration without replaying known work."
      }
    end

    def classify_job_workflow_drift
      jobs.filter_map do |job|
        active = active_runtime_workflows_for_job(job)
        next if legal_active_workflows?(job, active, latest: latest_workflow_for_job(job))

        issue(
          kind: :job_workflow_state_drift,
          severity: :warning,
          affected_ids: { job_ids: [ job.id ], workflow_ids: active.map(&:id) },
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_review_state_transition",
          evidence: { job_state: job.state, active_runtime_workflows: active.map { |workflow| [ workflow.id, workflow.state ] } },
          explanation: "#{job_label(job)} is #{job.state} while it still has active WorkUnit-owned runtime work."
        )
      end
    end

    def classify_failed_jobs_with_active_repair_work
      jobs.filter_map do |job|
        next unless job.failed?

        active = active_runtime_workflows_for_job(job)
        repair_workflows = active.select { |workflow| repair_workflow?(workflow) }
        next if repair_workflows.empty?

        units = active_work_units_for_job(job)
        issue(
          kind: :failed_job_active_repair_work,
          severity: :info,
          affected_ids: ids_for(job).merge(
            workflow_ids: repair_workflows.map(&:id),
            work_unit_ids: units.select { |unit| repair_workflow?(unit.workflow) || repair_work_unit?(unit) }.map(&:id)
          ),
          safe_to_auto_repair: false,
          recommended_repair_action: "monitor_active_repair_work",
          evidence: {
            job_state: job.state,
            active_repair_workflows: repair_workflows.map { |workflow| [ workflow.id, workflow.trigger_kind, workflow.state ] },
            active_work_units: units.map { |unit| [ unit.id, unit.kind, unit.state, unit.workflow_id ] }
          },
          explanation: "#{job_label(job)} is failed, but active repair work is already running or queued."
        )
      end
    end

    def active_runtime_workflows_for_job(job)
      @active_runtime_workflows_for_job ||= {}
      @active_runtime_workflows_for_job[job.id] ||= begin
        WorkUnits::TerminalWorkflowSync.for_job(job) if execute_repairs?
        active_work_units_for_job(job)
          .select { |unit| first_class_work_unit?(unit) }
          .filter_map(&:workflow)
          .uniq(&:id)
          .sort_by { |workflow| [ workflow.created_at || Time.zone.at(0), workflow.id || 0 ] }
      end
    end

    def active_work_unit_owned_workflows_for_job(job)
      @active_work_unit_owned_workflows_for_job ||= {}
      @active_work_unit_owned_workflows_for_job[job.id] ||= begin
        WorkUnits::TerminalWorkflowSync.for_job(job) if execute_repairs?
        active_work_units_for_job(job)
          .filter_map(&:workflow)
          .uniq(&:id)
          .sort_by { |workflow| [ workflow.created_at || Time.zone.at(0), workflow.id || 0 ] }
      end
    end

    def active_runtime_workflows
      @active_runtime_workflows ||= jobs
        .flat_map { |job| active_runtime_workflows_for_job(job) }
        .uniq(&:id)
    end

    def active_runtime_work_units
      @active_runtime_work_units ||= work_units
        .select { |unit| unit.active? && unit.workflow && !unit.workflow.terminal? }
        .uniq(&:id)
    end

    def active_work_units_for_job(job)
      @active_work_units_for_job ||= {}
      @active_work_units_for_job[job.id] ||= work_units.select do |unit|
        next false if unit.workflow&.terminal?

        unit.active? && unit.work_unit_members.any? { |member| member.job_id == job.id }
      end.sort_by { |unit| [ unit.created_at || Time.zone.at(0), unit.id || 0 ] }.reverse
    end

    def first_class_work_unit?(unit)
      WorkDefinitions.for(unit.kind).first_class?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def active_repair_workflows?(workflows)
      workflows.any? { |workflow| repair_workflow?(workflow) }
    end

    def repair_workflow?(workflow)
      return false unless workflow&.trigger_kind

      WorkDefinitions.for(workflow.trigger_kind).active_repair_work?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def repair_work_unit?(unit)
      return false unless unit&.kind

      WorkDefinitions.for(unit.kind).active_repair_work?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def retry_workflow_attempt?(workflow)
      return false unless workflow

      definition = WorkDefinitions.for(workflow.work_unit&.kind || workflow.trigger_kind)
      definition.retry_workflow_attempt?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def expected_start_blocked_workflow?(job, workflow)
      return false unless workflow.queued?
      return false unless workflow.first_step&.runs&.none?

      if WorkUnits::StartBlock.for(workflow).blocked_for?(StepDispatcher::MAIN_HEALTH_BLOCK_REASON)
        # Follow-up workflows on implemented Jobs are allowed to sit queued
        # while main health is red. `classify_start_blocks` reports the real
        # blocker; surfacing this as generic state drift sends operators down
        # the wrong recovery path.
        return job.implemented?
      end

      false
    end

    def classify_closed_jobs_with_active_runtime_work
      jobs.select(&:closed?).flat_map do |job|
        active = active_work_unit_owned_workflows_for_job(job).map { |workflow| [ workflow, nil ] }
        terminal_owned = WorkUnits::TerminalWorkflowSync
          .terminal_work_unit_owned_active_workflows_for_job(job)
          .map { |ownership| [ ownership.workflow, ownership.work_unit ] }

        (active + terminal_owned).uniq { |workflow, _unit| workflow.id }
          .map do |workflow, terminal_unit|
            issue(
              kind: :closed_job_active_runtime_work,
              severity: :critical,
              affected_ids: ids_for(workflow).merge(
                job_ids: [ job.id ],
                work_unit_ids: [ terminal_unit&.id, workflow.work_unit&.id ].compact.uniq
              ),
              safe_to_auto_repair: workflow.may_cancel?,
              recommended_repair_action: "cancel_workflow_for_closed_job",
              evidence: workflow_evidence(workflow).merge(
                job_finished_at: job.finished_at&.iso8601,
                job_closure_reason: job.closure_reason,
                terminal_work_unit_id: terminal_unit&.id,
                terminal_work_unit_state: terminal_unit&.state,
                active_step_states: workflow.steps.where(state: %w[queued running]).pluck(:id, :kind, :state)
              ),
              explanation: "Closed #{job_label(job)} still has active WorkUnit-owned Workflow ##{workflow.id}; that work should be cancelled."
            )
          end
      end
    end

    def classify_closed_jobs_with_active_work_units
      jobs.select(&:closed?).flat_map do |job|
        work_units
          .select { |unit| closed_job_stale_work_unit?(job, unit) }
          .map do |unit|
            active_locks = unit.work_unit_locks.select(&:active?)
            issue(
              kind: :closed_job_active_work_unit,
              severity: :critical,
              affected_ids: ids_for(unit).merge(job_ids: (ids_for(unit)[:job_ids] | [ job.id ])),
              safe_to_auto_repair: true,
              recommended_repair_action: "finish_work_unit_for_closed_job",
              evidence: {
                job_id: job.id,
                job_finished_at: job.finished_at&.iso8601,
                job_closure_reason: job.closure_reason,
                work_unit_id: unit.id,
                work_unit_kind: unit.kind,
                work_unit_state: unit.state,
                work_unit_scope_type: unit.scope_type,
                work_unit_scope_id: unit.scope_id,
                workflow_id: unit.workflow_id,
                workflow_state: unit.workflow&.state,
                active_lock_ids: active_locks.map(&:id),
                active_lock_keys: active_locks.map(&:lock_key)
              },
              explanation: "Closed #{job_label(job)} still has active job-scoped WorkUnit ##{unit.id}; that stale runtime ownership should be finished."
            )
          end
      end
    end

    def classify_closed_jobs_with_requested_work_intents
      jobs.select(&:closed?).flat_map do |job|
        work_intents.select do |intent|
          closed_job_obsoletes_intent?(job, intent)
        end.map do |intent|
          issue(
            kind: :closed_job_requested_work_intent,
            severity: :warning,
            affected_ids: ids_for(intent).merge(job_ids: [ job.id ]),
            safe_to_auto_repair: intent.requested? || intent.waiting?,
            recommended_repair_action: "cancel_work_intent_for_closed_job",
            evidence: {
              job_id: job.id,
              job_finished_at: job.finished_at&.iso8601,
              job_closure_reason: job.closure_reason,
              work_intent_id: intent.id,
              work_intent_kind: intent.kind,
              work_intent_state: intent.state,
              work_intent_scope_type: intent.scope_type,
              work_intent_scope_id: intent.scope_id,
              member_job_ids: member_job_ids_for_intent(intent),
              terminal_work_unit_ids: terminal_work_unit_ids_for_intent(intent)
            },
            explanation: "Closed #{job_label(job)} still has requested WorkIntent ##{intent.id}; that desired work is obsolete."
          )
        end
      end
    end

    def classify_landed_jobs_with_open_source_issues
      jobs.filter_map do |job|
        next unless job.closed? && job.issue? && !job.investigation? && job.issue_number.present?
        next if job.source_issue_closed_at.present?
        next unless job.landed_sha.present? || job.closure_reason == "pr_merged"

        issue(
          kind: :landed_job_open_source_issue,
          severity: :warning,
          affected_ids: ids_for(job),
          safe_to_auto_repair: true,
          recommended_repair_action: "close_landed_job_source_issue",
          evidence: {
            job_id: job.id,
            issue_number: job.issue_number,
            landed_sha: job.landed_sha,
            closure_reason: job.closure_reason
          },
          explanation: "Landed #{job_label(job)} may still have an open source issue; GitHub state must be reconciled."
        )
      end
    end

    def closed_job_obsoletes_intent?(job, intent)
      return false unless intent.requested? || intent.waiting?
      return false if active_work_unit_ids_for_intent(intent).any?

      if intent.scope_type == "job"
        return intent.scope_id.to_i == job.id
      end

      member_ids = member_job_ids_for_intent(intent)
      return false unless member_ids.include?(job.id)
      return false if member_ids.empty?

      Job.where(id: member_ids).where.not(state: "closed").none?
    end

    def classify_superseded_active_runtime_work
      jobs.reject(&:closed?).flat_map do |job|
        active = active_runtime_workflows_for_job(job)
        active = active.reject do |workflow|
          patient_rebase_waiting_for_active_workflow?(workflow) || waiting_behind_job_lock?(workflow)
        end
        next [] if active.size < 2

        keeper = active.last
        active[0...-1].map do |workflow|
          issue(
            kind: :superseded_active_runtime_work,
            severity: :error,
            affected_ids: ids_for(workflow).merge(job_ids: [ job.id ], workflow_ids: [ workflow.id, keeper.id ]),
            safe_to_auto_repair: workflow.may_cancel?,
            recommended_repair_action: "cancel_superseded_active_workflow",
            evidence: workflow_evidence(workflow).merge(
              keeper_workflow_id: keeper.id,
              keeper_trigger_kind: keeper.trigger_kind,
              keeper_workflow_state: keeper.state,
              active_runtime_workflows: active.map { |candidate| [ candidate.id, candidate.trigger_kind, candidate.state ] }
            ),
            explanation: "#{job_label(job)} has multiple active WorkUnit-owned Workflows; older Workflow ##{workflow.id} is superseded by newer active Workflow ##{keeper.id}."
          )
        end
      end
    end

    # ChatFeedback, Rebase and StackRebase materialize behind the Job lock and
    # wait for it (WorkDefinitions#materialize_behind_active_lock?). Until such
    # a Workflow starts it is queued work, not a second attempt; treating it as
    # the "keeper" would cancel the running Workflow it is waiting for.
    def waiting_behind_job_lock?(workflow)
      workflow.queued? && workflow.work_definition.materialize_behind_active_lock?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def patient_rebase_waiting_for_active_workflow?(workflow)
      workflow.work_unit&.blocked_reason == WorkUnits::Gates::PatientRebase::REASON &&
        RebaseRequestOrigin.for(workflow.artifact("requested_by") || "system").patient?
    end

    def closed_job_stale_work_unit?(job, unit)
      return false unless unit.active?
      return false unless unit.scope_type == "job" && unit.scope_id.to_i == job.id

      unit.workflow.nil?
    end

    # A workflow-less unit (an emergency merge) holds its lock only for one
    # external call; it is stale only once it has outlived that.
    def workflowless_unit_in_progress?(unit)
      definition = WorkDefinitions.registry[unit.kind]
      return false unless definition&.workflowless

      (unit.started_at || unit.created_at) > @now - definition::STALE_AFTER
    end

    def closed_job_scoped_unit?(unit)
      return false unless unit.scope_type == "job"

      jobs.any? { |job| job.id == unit.scope_id.to_i && job.closed? }
    end

    def closed_job_scoped_intent?(intent)
      return false unless intent.scope_type == "job"

      jobs.any? { |job| job.id == intent.scope_id.to_i && job.closed? }
    end

    def classify_unambiguous_job_state_drift
      jobs.filter_map do |job|
        next unless ReconcileJobStatesJob::RECONCILABLE_STATES.include?(job.state)
        latest = latest_workflow_for_job(job)
        # A blocked Workflow's own WorkUnit stays active by design; the Plan
        # decides for itself whether anything else is progressing.
        next if latest&.terminal? && !latest.blocked? && active_runtime_work_for_job?(job)

        plan = ReconcileJobStatesJob::Plan.for(job)
        next unless plan

        issue(
          kind: :unambiguous_job_state_drift,
          severity: :warning,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest&.id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "reconcile_job_state",
          evidence: {
            job_state: plan.from_state,
            target_state: plan.target_state,
            latest_workflow_id: latest&.id,
            latest_workflow_state: latest&.state,
            reason: plan.reason
          },
          explanation: "#{job_label(job)} has unambiguous Workflow-derived state drift."
        )
      end
    end

    def classify_jobs_without_active_runtime_work
      jobs.filter_map do |job|
        next unless job.state.in?(%w[running landing])
        active_runtime_workflows = active_runtime_workflows_for_job(job)
        next if active_runtime_workflows.any?
        next if job.landing? && active_landing_work_for_job?(job)
        latest = latest_workflow_for_job(job)
        # Held on an agent-blocked workflow: stale_agent_blocked_workflow
        # already asks the operator, and the Job is waiting on purpose.
        next if latest && blocked_workflow_holds_its_job?(latest) && latest.work_unit&.active?

        if job.landing?
          next unless landing_slot_orphaned?(job)

          next issue(
            kind: :landing_job_without_active_runtime_work,
            severity: :critical,
            affected_ids: ids_for(job).merge(workflow_ids: [ latest&.id ]),
            safe_to_auto_repair: job.may_defer_landing?,
            recommended_repair_action: "defer_orphaned_landing_job",
            evidence: {
              job_state: job.state,
              latest_workflow_id: latest&.id,
              latest_workflow_state: latest&.state,
              latest_workflow_trigger_kind: latest&.trigger_kind,
              updated_at: job.updated_at&.iso8601
            },
            explanation: "#{job_label(job)} is occupying the landing slot, but no active WorkUnit owns landing work for it."
          )
        end

        next unless older_than?(job.updated_at, RESOURCE_CONGESTION_CHECK_AFTER)

        issue(
          kind: :job_without_active_runtime_work,
          severity: :critical,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest&.id ]),
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_review_state_transition",
          evidence: {
            job_state: job.state,
            latest_workflow_id: latest&.id,
            latest_workflow_state: latest&.state,
            updated_at: job.updated_at&.iso8601
          },
          explanation: "#{job_label(job)} is #{job.state}, but has no active WorkUnit-owned runtime work."
        )
      end
    end

    def classify_landing_work_job_state_drift
      jobs.filter_map do |job|
        next if job.closed? || job.landing?
        next unless job.running? || job.approved?

        active_units = active_landing_work_units_for_job(job)
        next if active_units.empty?

        workflows = active_units.filter_map(&:workflow)
        issue(
          kind: :landing_work_job_state_drift,
          severity: :critical,
          affected_ids: ids_for(job).merge(
            workflow_ids: workflows.map(&:id),
            work_unit_ids: active_units.map(&:id)
          ),
          safe_to_auto_repair: true,
          recommended_repair_action: "repair_landing_work_job_state",
          evidence: {
            job_state: job.state,
            work_unit_ids: active_units.map(&:id),
            work_unit_kinds: active_units.map(&:kind).uniq,
            workflow_ids: workflows.map(&:id),
            workflow_trigger_kinds: workflows.map(&:trigger_kind).uniq
          },
          explanation: "#{job_label(job)} has active landing work but is marked #{job.state}, so it is invisible to landing lifecycle handling."
        )
      end
    end

    # A unit blocked on a reason only an operator can clear (no capable worker
    # in the fleet) is not about to run, so holding the repository landing slot
    # starves every other approved Job in that repository -- indefinitely, and
    # with nothing recorded as failed. WorkUnit#block! surrenders the slot going
    # forward; this repairs units that were already parked on it.
    def classify_externally_blocked_landing_slot
      repository_ids = jobs.map(&:repository_id).compact.uniq
      return [] if repository_ids.empty?

      WorkUnit
        .joins(:work_unit_locks)
        .where(state: "blocked", blocked_reason: WorkUnit::EXTERNALLY_CLEARED_BLOCKED_REASONS)
        .where(work_unit_locks: { released_at: nil })
        .where("work_unit_locks.lock_key LIKE ?", "#{WorkUnit::LANDING_LOCK_KEY_PREFIX}%")
        .where(repository_id: repository_ids)
        .distinct
        .filter_map do |unit|
          lock_keys = unit.work_unit_locks.active
                          .where("lock_key LIKE ?", "#{WorkUnit::LANDING_LOCK_KEY_PREFIX}%")
                          .pluck(:lock_key)
          next if lock_keys.empty?

          issue(
            kind: :externally_blocked_landing_slot,
            severity: :critical,
            affected_ids: { work_unit_ids: [ unit.id ], workflow_ids: [ unit.workflow_id ].compact },
            safe_to_auto_repair: true,
            recommended_repair_action: "release_externally_blocked_landing_slot",
            evidence: {
              work_unit_id: unit.id,
              work_unit_kind: unit.kind,
              blocked_reason: unit.blocked_reason,
              blocked_since: unit.blocked_at,
              lock_keys: lock_keys,
              landing_lanes: lock_keys.map { |key| WorkDefinitions.landing_lane_for_key(key) }
            },
            explanation: "WorkUnit ##{unit.id} is blocked on #{unit.blocked_reason}, which clears only by operator action, " \
                         "yet it still holds #{lock_keys.join(', ')} and is blocking every other landing in the repository."
          )
        end
    end

    def classify_urgent_blocked_landing_slot
      work_units.filter_map do |unit|
        next unless unit.blocked? && unit.blocked_reason == "urgent_job_active"

        workflow = unit.workflow
        next unless workflow&.queued_landing_before_first_run?

        lock_keys = unit.work_unit_locks.active
                        .where("lock_key LIKE ?", "#{WorkUnit::LANDING_LOCK_KEY_PREFIX}%")
                        .pluck(:lock_key)
        next if lock_keys.empty?

        blocker_jobs = LandingQueueProcessor.unrelated_urgent_jobs_for(workflow.job)
        next if blocker_jobs.empty?

        issue(
          kind: :urgent_blocked_landing_slot,
          severity: :critical,
          affected_ids: ids_for(workflow).merge(work_unit_ids: [ unit.id ], job_ids: ([ workflow.job_id ] + blocker_jobs.map(&:id))),
          safe_to_auto_repair: true,
          recommended_repair_action: "release_urgent_blocked_landing_slot",
          evidence: workflow_evidence(workflow).merge(
            work_unit_id: unit.id,
            lock_owner: unit.slug,
            lock_keys: lock_keys,
            landing_lanes: lock_keys.map { |key| WorkDefinitions.landing_lane_for_key(key) },
            blocked_workflow: workflow.slug,
            urgent_blocker_jobs: blocker_jobs.map { |job| { id: job.id, slug: job.slug, state: job.state } },
            automatic_action: "release repository landing lock only",
            resulting_queue_wake: "LandingQueueProcessorJob"
          ),
          explanation: "#{unit.slug} owns #{lock_keys.join(', ')} while #{workflow.slug} is blocked before its first Run by " \
                       "#{blocker_jobs.map(&:slug).join(', ')}; release only the repository landing slot and wake the landing queue."
        )
      end
    end

    # The companion to classify_externally_blocked_landing_slot, and
    # deliberately independent of it. Releasing the lock and freeing the Job
    # are two different conditions: once the lock has been released the Job can
    # still be sitting in `landing`, and JobBundleDispatcher falls back to
    # `Job.landing` when no unit holds the slot, so the Job alone keeps the
    # queue blocked. Keying this off the lock would mean it could never fire
    # for exactly that state.
    def classify_stranded_landing_job
      jobs.filter_map do |job|
        next unless job.landing?

        units = work_units.select do |unit|
          unit.active? &&
            WorkDefinitions.landing_work_unit_kinds.include?(unit.kind) &&
            unit.work_unit_members.any? { |member| member.job_id == job.id }
        end
        next if units.empty?
        next unless units.all? { |unit| externally_blocked?(unit) }

        issue(
          kind: :stranded_landing_job,
          severity: :critical,
          affected_ids: ids_for(job).merge(work_unit_ids: units.map(&:id)),
          safe_to_auto_repair: true,
          recommended_repair_action: "defer_stranded_landing_job",
          evidence: {
            job_state: job.state,
            work_unit_ids: units.map(&:id),
            blocked_reasons: units.map(&:blocked_reason).uniq
          },
          explanation: "#{job_label(job)} is marked landing, but every landing unit on it is blocked on a condition " \
                       "only an operator can clear, so it reads as a landing in progress and blocks the repository's queue."
        )
      end
    end

    def classify_succeeded_merge_trains_with_failed_members
      job_ids = jobs.map(&:id)
      return [] if job_ids.empty?

      MergeTrain
        .where(state: "succeeded")
        .joins(:members)
        .where(merge_train_members: { job_id: job_ids, state: "failed" })
        .distinct
        .includes(members: :job)
        .filter_map do |train|
          repairable_members = train.members.select do |member|
            member.state == "failed" && !member.job.closed? && merge_train_member_repairable?(train, member.job)
          end
          next if repairable_members.empty?

          issue(
            kind: :succeeded_merge_train_failed_member_reconciliation,
            severity: :critical,
            affected_ids: { job_ids: repairable_members.map(&:job_id) },
            safe_to_auto_repair: true,
            recommended_repair_action: "repair_merge_train_member_reconciliation",
            evidence: {
              merge_train_id: train.id,
              epic_id: train.epic_id,
              repository_id: train.repository_id,
              integration_sha: train.integration_sha,
              failed_member_job_ids: train.members.select { |member| member.state == "failed" }.map(&:job_id),
              repairable_member_job_ids: repairable_members.map(&:job_id)
            },
            explanation: "MergeTrain ##{train.id} succeeded, but #{repairable_members.size} member Job(s) were left failed even though this train recorded their implementation commits."
          )
        end
    end

    def classify_stale_active_merge_trains_without_runtime
      MergeTrain
        .active
        .includes(:epic, members: :job)
        .filter_map do |train|
          next unless stale_active_merge_train_without_runtime?(train)

          member_jobs = train.members.map(&:job).compact
          issue(
            kind: :stale_active_merge_train_without_runtime,
            severity: :critical,
            affected_ids: { job_ids: member_jobs.map(&:id) },
            safe_to_auto_repair: true,
            recommended_repair_action: "fail_stale_active_merge_train",
            evidence: {
              merge_train_id: train.id,
              state: train.state,
              epic_id: train.epic_id,
              repository_id: train.repository_id,
              member_job_ids: member_jobs.map(&:id),
              active_workflow_ids: active_merge_train_workflow_ids(train),
              active_work_unit_ids: active_merge_train_work_unit_ids(train)
            },
            explanation: "MergeTrain ##{train.id} is still #{train.state}, but no active Workflow or WorkUnit owns it; mark the stale train failed so its approved members can be landed by a fresh train."
          )
        end
    end

    # How long a scheduled-but-not-yet-performed relaunch shields a preserved
    # train from the reaper. Generous next to MergeTrainFailureHandler's
    # 30-second relaunch delay, because the control-plane queue can be backed
    # up; bounded so a relaunch whose worker died still frees the train.
    PRESERVED_MERGE_TRAIN_RELAUNCH_GRACE = MergeTrainOwnership::RELAUNCH_GRACE

    # Shared with FailStaleActiveMergeTrain's re-check (MergeTrainOwnership):
    # queued, running or blocked train Workflows, active units, and a pending
    # preserved-train relaunch all own the train.
    def stale_active_merge_train_without_runtime?(train)
      return false unless train.updated_at < 2.minutes.ago

      !merge_train_ownership(train).owned?
    end

    def merge_train_ownership(train)
      @merge_train_ownership ||= {}
      @merge_train_ownership[train.id] ||= MergeTrainOwnership.new(train, pending_relaunches: pending_merge_train_relaunches)
    end

    def pending_merge_train_relaunches
      @pending_merge_train_relaunches ||= MergeTrainOwnership.pending_relaunches
    end

    def active_merge_train_workflow_ids(train)
      merge_train_ownership(train).active_workflow_ids
    end

    def active_merge_train_work_unit_ids(train)
      merge_train_ownership(train).active_work_unit_ids
    end

    def merge_train_member_repairable?(train, job)
      return false if train.integration_sha.blank?

      window_end = train.finished_at || now
      LandedCommit.where(landable: job, kind: "implementation")
        .where(created_at: train.created_at..window_end)
        .exists?
    end

    def classify_releasable_epic_blocked_jobs
      jobs.filter_map do |job|
        next unless job.blocked_by_epic?
        next unless job.epic&.releases_jobs_for_execution?
        next unless job.dependencies_satisfied_for_execution?
        next if active_runtime_work_for_job?(job)

        latest = latest_workflow_for_job(job)
        issue(
          kind: :releasable_epic_blocked_job,
          severity: :warning,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest&.id ]),
          safe_to_auto_repair: job.may_release_epic_block?,
          recommended_repair_action: "release_epic_blocked_job",
          evidence: {
            job_state: job.state,
            epic_id: job.epic_id,
            epic_state: job.epic&.state,
            epic_releases_jobs_for_execution: true,
            latest_workflow_id: latest&.id,
            latest_workflow_state: latest&.state,
            unsatisfied_dependencies: []
          },
          explanation: "#{job_label(job)} is still blocked by #{job.epic.slug}, but the Epic and Job dependencies are ready."
        )
      end
    end

    def classify_checkpoint_backed_blocked_workflows
      workflows.select(&:blocked?).filter_map do |workflow|
        job = workflow.job
        next unless job&.failed?
        next unless workflow == latest_workflow_for_job(job)

        eligibility = BaseRefreshRetryEligibility.call(job: job, source_workflow_id: workflow.id)
        next unless eligibility.eligible?

        issue(
          kind: :checkpoint_backed_blocked_workflow,
          severity: :warning,
          affected_ids: ids_for(workflow),
          safe_to_auto_repair: true,
          recommended_repair_action: "refresh_base_from_blocked_checkpoint",
          evidence: workflow_evidence(workflow).merge(
            checkpoint_id: eligibility.checkpoint.id,
            checkpoint_sha: eligibility.checkpoint.commit_sha,
            checkpoint_ref: eligibility.checkpoint.remote_ref
          ),
          explanation: "A terminal blocked Workflow has a verified durable mutation checkpoint and no active ownership, so it can be restored onto the current effective base."
        )
      end
    end

    def classify_queued_jobs_cancelled_by_epic_workflow_conflict
      jobs.filter_map do |job|
        next unless job.queued?
        next if active_runtime_work_for_job?(job)

        latest = latest_workflow_for_job(job)
        next unless latest&.cancelled?
        next unless cancelled_workflow_reason(latest) == EpicWorkflowLock::BLOCK_REASON
        next if active_epic_wide_workflow_for_job?(job)
        next unless job.dependencies_satisfied_for_execution?

        issue(
          kind: :queued_job_after_epic_workflow_conflict,
          severity: :warning,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest.id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "retry_job_after_epic_workflow_conflict",
          evidence: {
            job_state: job.state,
            latest_workflow_id: latest.id,
            latest_workflow_state: latest.state,
            latest_workflow_trigger_kind: latest.trigger_kind,
            cancelled_reason: cancelled_workflow_reason(latest),
            cancelled_details: cancelled_workflow_details(latest)
          },
          explanation: "#{job_label(job)} is queued with no active Workflow after its latest Workflow was cancelled for an Epic-wide workflow lock."
        )
      end
    end

    def classify_queued_jobs_cancelled_without_active_workflow
      jobs.filter_map do |job|
        next unless job.queued?
        next if active_runtime_work_for_job?(job)

        latest = latest_workflow_for_job(job)
        next unless recoverable_cancelled_workflow_for_queued_job?(job, latest)
        next if cancelled_start_block_still_active?(latest)
        next if ReconcileJobStatesJob::Plan.for(job)

        issue(
          kind: :queued_job_after_cancelled_workflow,
          severity: :warning,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest.id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "retry_job_after_cancelled_workflow",
          evidence: {
            job_state: job.state,
            latest_workflow_id: latest.id,
            latest_workflow_state: latest.state,
            latest_workflow_trigger_kind: latest.trigger_kind,
            cancelled_reason: cancelled_workflow_reason(latest),
            retry_cancelled_reason: latest.artifact("retry_cancelled_reason"),
            start_cancelled_reason: latest.artifact("start_cancelled_reason"),
            main_broken: latest.artifact("main_broken")
          },
          explanation: "#{job_label(job)} is queued with no active Workflow after its latest Workflow was cancelled without a terminal or deliberate cancellation marker."
        )
      end
    end

    def classify_queued_jobs_cancelled_with_active_start_block
      jobs.filter_map do |job|
        next unless job.queued?
        next if active_runtime_work_for_job?(job)

        latest = latest_workflow_for_job(job)
        next unless recoverable_cancelled_workflow_for_queued_job?(job, latest, include_active_start_block: true)
        next unless cancelled_start_block_still_active?(latest)
        next if ReconcileJobStatesJob::Plan.for(job)

        check_after = cancelled_start_block_check_after(latest)
        issue(
          kind: :queued_job_after_cancelled_start_block,
          severity: :info,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest.id ], work_unit_ids: [ latest.work_unit&.id ].compact),
          safe_to_auto_repair: false,
          recommended_repair_action: "wait_for_cancelled_start_block_to_clear",
          check_after: check_after,
          evidence: {
            job_state: job.state,
            latest_workflow_id: latest.id,
            latest_workflow_state: latest.state,
            latest_workflow_trigger_kind: latest.trigger_kind,
            cancelled_reason: cancelled_workflow_reason(latest),
            start_blocked_reason: start_block_reason(latest),
            start_blocked_details: start_block_details(latest),
            start_blocked_next_check_at: start_block_next_check_at(latest)&.iso8601
          },
          explanation: "#{job_label(job)} is queued after #{latest.slug} was cancelled before its first Run, but the recorded start block is still active: #{start_block_reason(latest)}."
        )
      end
    end

    def classify_approved_jobs_with_landing_start_blockers
      jobs.filter_map do |job|
        next unless job.approved?
        next unless job.landing_failure_kind&.landing_start_blocker?
        next if active_runtime_work_for_job?(job)

        issue(
          kind: :approved_job_landing_start_blocked,
          severity: :warning,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest_workflow_for_job(job)&.id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "clear_landing_start_blocker_and_wake_queue",
          evidence: {
            job_state: job.state,
            epic_id: job.epic_id,
            repository_id: job.repository_id,
            landing_failure_reason: job.landing_failure_reason,
            latest_workflow_id: latest_workflow_for_job(job)&.id,
            latest_workflow_state: latest_workflow_for_job(job)&.state,
            active_repository_landing_job_id: Job.landing.where(repository_id: job.repository_id).where.not(id: job.id).order(:id).pick(:id)
          },
          explanation: "Approved #{job_label(job)} has a transient landing-start blocker; it should re-enter the landing queue instead of requiring an immediate manual dispatch."
        )
      end
    end

    def classify_approved_jobs_missing_pr
      jobs.filter_map do |job|
        next unless job.approved?
        next if job.pr_number.present? || job.external_pr_number.present? || job.fork_review_pr_number.present?
        next if job.infrastructure_job?
        next if job.main_branch_repair?
        next if active_runtime_work_for_job?(job)

        issue(
          kind: :approved_job_missing_pr,
          severity: :critical,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest_workflow_for_job(job)&.id ].compact),
          safe_to_auto_repair: job.may_force_fail?,
          recommended_repair_action: "fail_approved_job_missing_pr",
          evidence: {
            job_state: job.state,
            latest_workflow_id: latest_workflow_for_job(job)&.id,
            latest_workflow_state: latest_workflow_for_job(job)&.state,
            latest_workflow_trigger_kind: latest_workflow_for_job(job)&.trigger_kind,
            pr_number: job.pr_number,
            external_pr_number: job.external_pr_number,
            fork_review_pr_number: job.fork_review_pr_number,
            landing_queue: landing_queue_evidence(job)
          },
          explanation: "Approved #{job_label(job)} has no tracked PR, so it cannot land and can block the landing queue."
        )
      end
    end

    def classify_implemented_jobs_missing_pr
      jobs.filter_map do |job|
        next unless job.implemented?
        next if job.pr_number.present? || job.external_pr_number.present? || job.fork_review_pr_number.present?
        next if job.infrastructure_job?
        next if job.main_branch_repair?

        latest_workflow = latest_workflow_for_job(job)
        next unless latest_workflow
        next unless ReconcileJobStatesJob.new.terminal_workflow?(latest_workflow)
        review_publication_step_kinds = review_publication_step_kinds_for(latest_workflow)
        next if review_publication_step_kinds.empty?
        review_publication_steps = steps_for_workflow(latest_workflow).select { |step| review_publication_step_kinds.include?(step.kind) }
        next if review_publication_steps.empty?
        next if review_publication_steps.any?(&:succeeded?)
        next if active_runtime_work_for_job?(job)

        issue(
          kind: :implemented_job_missing_pr,
          severity: :critical,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest_workflow.id ]),
          safe_to_auto_repair: job.may_force_fail?,
          recommended_repair_action: "fail_implemented_job_missing_pr",
          evidence: {
            job_state: job.state,
            latest_workflow_id: latest_workflow.id,
            latest_workflow_state: latest_workflow.state,
            latest_workflow_trigger_kind: latest_workflow.trigger_kind,
            review_publication_steps: review_publication_steps.map { |step| [ step.id, step.kind, step.state ] },
            pr_number: job.pr_number,
            external_pr_number: job.external_pr_number,
            fork_review_pr_number: job.fork_review_pr_number
          },
          explanation: "#{job_label(job)} is implemented, but its PR-producing Workflow did not publish a tracked PR."
        )
      end
    end

    def landing_slot_orphaned?(job)
      !active_landing_work_for_job?(job)
    end

    def landing_start_blocked_workflow?(workflow)
      workflow.job&.landing? &&
        workflow.landing_workflow? &&
        start_block_reason(workflow).present?
    end

    def landing_queue_evidence(job)
      entry = LandingQueueProcessor.entries(Job.where(id: job.id)).find { |candidate| candidate.job_id == job.id }
      return unless entry

      {
        position: entry.position,
        eligible: entry.eligible?,
        blocked_reason: entry.blocked_reason,
        waiting_for_job_ids: entry.waiting_for_jobs.map(&:id),
        blocker_job_ids: entry.blocker_jobs.map(&:id)
      }
    end

    # Internal anchor Jobs that do not require operator review can be stranded
    # open when a lifecycle hook is skipped or raises after their Workflow is
    # already terminal. This is the safety net.
    def classify_completed_infrastructure_jobs
      jobs.filter_map do |job|
        next if job.closed?

        latest_workflow = latest_workflow_for_job(job)
        closure_reason = completed_internal_job_closure_reason(job, latest_workflow)
        next unless closure_reason
        next unless job.implemented? || ReconcileJobStatesJob.new.terminal_workflow?(latest_workflow)

        issue(
          kind: :completed_infrastructure_job,
          severity: :info,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest_workflow&.id ]),
          safe_to_auto_repair: true,
          recommended_repair_action: "close_completed_infrastructure_job",
          evidence: {
            job_kind: job.kind,
            job_state: job.state,
            latest_workflow_id: latest_workflow&.id,
            latest_workflow_state: latest_workflow&.state,
            closure_reason: closure_reason
          },
          explanation: "#{job.kind.humanize} #{job_label(job)} is complete and can be closed."
        )
      end
    end

    def classify_stuck_main_branch_repair_jobs
      jobs.filter_map do |job|
        next unless job.main_branch_repair?
        next unless BaseBranchHealth.stuck_repair_job(job.repository, now: now) == job

        latest_workflow = latest_workflow_for_job(job)
        issue(
          kind: :stuck_main_branch_repair_job,
          severity: :critical,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest_workflow&.id ]),
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_review_main_branch_repair",
          evidence: {
            job_state: job.state,
            repository_id: job.repository_id,
            repository_slug: job.repository.slug,
            main_health: job.repository.main_health,
            ci_health: job.repository.ci_health,
            grader_health: job.repository.grader_health,
            last_health_checked_sha: job.repository.last_health_checked_sha,
            updated_at: job.updated_at&.iso8601,
            latest_workflow_id: latest_workflow&.id,
            latest_workflow_state: latest_workflow&.state,
            latest_workflow_trigger_kind: latest_workflow&.trigger_kind
          },
          explanation: "Main remains broken for #{job.repository.slug}, but repair #{job_label(job)} is #{job.state} and has not progressed."
        )
      end
    end

    def completed_internal_job_closure_reason(job, latest_workflow)
      return job.kind if job.infrastructure_job?

      return unless job.main_branch_repair?
      return unless latest_workflow&.trigger_kind == "main_branch_repair"
      return unless latest_workflow.succeeded?
      return unless latest_workflow.artifact("preflight_passed")
      return if job.pr_number.present? || job.external_pr_number.present?

      "preflight_passed"
    end

    def classify_start_blocks
      workflows.filter_map do |workflow|
        if workflow.running? && phase_start_block_recheck_due?(workflow)
          reason = start_block_reason(workflow)
          next unless resource_admission_block_reason?(reason)
          details = start_block_details(workflow)

          next issue(
            kind: :resource_admission_start_block,
            severity: :error,
            affected_ids: ids_for(workflow).merge(step_ids: [ details.to_h["phase_step_id"] ].compact),
            safe_to_auto_repair: true,
            recommended_repair_action: "resume_deferred_phase",
            evidence: workflow_evidence(workflow).merge(
              start_blocked_reason: reason,
              start_blocked_next_check_at: start_block_next_check_at(workflow)&.iso8601,
              phase_step_id: details.to_h["phase_step_id"],
              phase_step_kind: details.to_h["phase_step_kind"]
            ),
            explanation: "Workflow ##{workflow.id} is paused at a phase boundary after its resource-admission recheck time elapsed."
          )
        end

        next unless workflow.queued? && start_blocked?(workflow)
        next if landing_start_blocked_workflow?(workflow)

        reason = start_block_reason(workflow)
        dependency_block = dependency_block_reason?(reason)
        admission_block = admission_block_reason?(reason)
        serialization_block = serialization_block_reason?(reason)
        issue(
          kind: start_block_issue_kind(dependency_block: dependency_block, admission_block: admission_block, serialization_block: serialization_block),
          severity: :info,
          affected_ids: ids_for(workflow),
          safe_to_auto_repair: false,
          recommended_repair_action: start_block_repair_action(dependency_block: dependency_block, admission_block: admission_block, serialization_block: serialization_block),
          check_after: start_block_next_check_at(workflow),
          evidence: workflow_evidence(workflow).merge(
            start_blocked_reason: reason,
            unsatisfied_dependencies: workflow.job.unsatisfied_dependencies.map(&:id)
          ),
          explanation: "Workflow ##{workflow.id} is intentionally blocked before start: #{reason}."
        )
      end
    end

    def start_block_issue_kind(dependency_block:, admission_block:, serialization_block: false)
      return :dependency_stack_start_block if dependency_block
      return :resource_admission_start_block if admission_block
      return :serialized_start_block if serialization_block

      :main_health_start_block
    end

    def start_block_repair_action(dependency_block:, admission_block:, serialization_block: false)
      return "wait_for_dependency_or_stack_readiness" if dependency_block
      return "wait_for_resource_admission" if admission_block
      return "wait_for_turn" if serialization_block

      "wait_for_main_health"
    end

    def phase_start_block_recheck_due?(workflow)
      reason = start_block_reason(workflow)
      return false if reason.blank?
      return false unless start_block_details(workflow).to_h["phase_step_id"].present?

      start_blocked_check_due?(workflow)
    end

    def resource_admission_block_reason?(reason)
      WorkflowAdmissionCapacityWakeup.admission_or_resource_reason?(reason)
    end

    def admission_block_reason?(reason)
      reason.to_s.in?([ StepDispatcher::ADMISSION_BLOCK_REASON, "admission_control" ])
    end

    def classify_main_broken_workflows
      workflows.filter_map do |workflow|
        next unless workflow.artifact("main_broken")
        next unless StepDispatcher.main_health_blocking?(workflow)

        issue(
          kind: :main_branch_broken,
          severity: :warning,
          affected_ids: ids_for(workflow),
          safe_to_auto_repair: false,
          recommended_repair_action: "wait_for_main_recovery",
          check_after: now + RESOURCE_CONGESTION_CHECK_AFTER,
          evidence: workflow_evidence(workflow).merge(main_broken: true),
          explanation: "Workflow ##{workflow.id} is blocked from retry because the base branch is marked broken."
        )
      end
    end

    def classify_resource_congestion
      issues = []
      # The agent cap is per subscription, so congestion is too: a queued Run
      # waits only when the subscription it spends is full.
      open_queued_runs = runs.select { |run| run.queued? && !run.job&.closed? }
      running_by_account = Run.running_agent_runs.group(:provider_account_id).count
      waiting = open_queued_runs.select do |run|
        max = Admission::AgentSlotQueue.limit_for(run)
        max.positive? && running_by_account.fetch(run.provider_account_id, 0) >= max
      end
      if waiting.any?
        sample = waiting.first
        issues << issue(
          kind: :resource_congestion,
          severity: :info,
          affected_ids: { run_ids: waiting.map(&:id) },
          safe_to_auto_repair: false,
          recommended_repair_action: "wait_for_agent_capacity",
          check_after: now + RESOURCE_CONGESTION_CHECK_AFTER,
          evidence: {
            max_concurrent_agent_runs: Admission::AgentSlotQueue.limit_for(sample),
            running_agent_runs: running_by_account.fetch(sample.provider_account_id, 0)
          },
          explanation: "Queued runs are waiting because their subscription's agent concurrency limit is saturated."
        )
      end

      if (disk = InstanceVersion.worst_data_root)&.data_root_alert?
        issues << issue(
          kind: :resource_congestion,
          severity: disk.data_root_alert_level == :critical ? :critical : :warning,
          affected_ids: {},
          safe_to_auto_repair: false,
          recommended_repair_action: "free_worker_data_root_space",
          evidence: { data_root: disk.data_root_usage_json },
          explanation: "A worker data root is under disk pressure."
        )
      end
      issues
    end

    # workflow-engine-v3 C2. Intake sat off the engine: because classification
    # is not a Run, the reconciler could not see a Job stuck waiting for one,
    # so ReapClassifierPendingJob reimplemented stale-work reaping that this
    # class already does properly. Detection belongs here; the bespoke sweep
    # does not.
    CLASSIFIER_PENDING_STUCK_AFTER = 10.minutes

    def classify_stalled_classifier_pending_jobs
      candidates = jobs.select { |job| job.state == "triaging" && Job::Kind.classifiable?(job.kind) }
      return [] if candidates.empty?

      latest_attempt_at_by_job_id = JobClassificationAttempt
        .where(job_id: candidates.map(&:id))
        .group(:job_id)
        .maximum(:started_at)

      # When the Job last entered triaging, not its updated_at: rebases,
      # merge-state polls and other unrelated writes touch the row every few
      # minutes, so a reopened Job with an open PR never aged past the
      # threshold and sat in triaging indefinitely.
      entered_triaging_at_by_job_id = StateTransition
        .where(subject_type: Job.polymorphic_name, subject_id: candidates.map(&:id), to_state: "triaging")
        .group(:subject_id)
        .maximum(:created_at)

      stalled = candidates.select do |job|
        last_classification_activity_at = [
          latest_attempt_at_by_job_id[job.id],
          entered_triaging_at_by_job_id[job.id],
          job.created_at
        ].compact.max
        next false unless last_classification_activity_at.present?
        next false unless last_classification_activity_at < now - CLASSIFIER_PENDING_STUCK_AFTER

        # `classifier_uncertain` belongs here too. It used to be terminal by
        # omission -- nothing re-ran the classifier, nothing reaped it, nothing
        # surfaced it -- so a single transient provider error stranded the Job
        # for good. The attempt cap keeps both uncertainty retries and repeated
        # pending re-enqueues from becoming a loop: after the retry budget is
        # spent by real classifier runs, a triaged Job is a person's problem,
        # and the triage decision opened alongside it is where that happens.
        if job.triaging_reason.to_s == "classifier_pending"
          job.classifier_attempts < Job::MAX_CLASSIFIER_ATTEMPTS
        else
          job.classifier_retry_available?
        end
      end
      return [] if stalled.empty?

      [
        issue(
          kind: :stalled_classifier_pending_job,
          severity: :warning,
          affected_ids: { job_ids: stalled.map(&:id) },
          safe_to_auto_repair: true,
          recommended_repair_action: "reclassify_stalled_intake",
          evidence: { stuck_after_minutes: CLASSIFIER_PENDING_STUCK_AFTER.to_i / 60, job_count: stalled.size },
          explanation: "Jobs are waiting on intake classification that never completed or ended uncertain."
        )
      ]
    end

    def classify_rate_limits
      ProviderCircuitBreaker.open_circuits(now: now, include_logs: false).map do |decision|
        issue(
          kind: :rate_limit,
          severity: decision.usage_limit? ? :error : :warning,
          affected_ids: {},
          safe_to_auto_repair: false,
          recommended_repair_action: decision.usage_limit? ? "operator_update_provider_quota" : "wait_for_provider_recovery",
          retry_after: decision.retry_after || (now + RATE_LIMIT_CHECK_AFTER),
          evidence: decision.as_json,
          explanation: "Provider #{decision.provider} is currently blocked by #{decision.reason}."
        )
      end
    end

    # Only a running Workflow: recover_missing_workspace acts on nothing else.
    # A failed one awaiting retry used to be flagged too, and its repair was
    # skipped on every pass; retrying it runs it again, and the running
    # Workflow is then recovered here.
    def classify_workspace_availability
      workflows.select(&:running?).filter_map do |workflow|
        next if workflow.job&.closed?
        next if WorkflowWorkspace.remote_owner_may_hold_workspace?(workflow)

        path = WorkflowWorkspace.path_for(workflow)
        next if File.directory?(path)
        next unless workflow_live_descendants?(workflow)

        issue(
          kind: :workspace_missing,
          severity: :critical,
          affected_ids: ids_for(workflow),
          safe_to_auto_repair: true,
          recommended_repair_action: "recover_missing_workspace",
          evidence: workflow_evidence(workflow).merge(
            workspace_path: path.to_s,
            worker_hostname: workflow.worker_hostname,
            worker_storage_key: workflow.worker_storage_key
          ),
          explanation: "Workflow ##{workflow.id} needs its workspace, but the directory is not present on the inspected worker."
        )
      end
    end

    def classify_resumable_sessions
      runs.select { |run| run.failed? && run.step&.agentic? }.filter_map do |run|
        next if run.job&.closed?
        next unless latest_workflow_run?(run)
        next unless failed_run_still_controls_step?(run)
        next if step_needs_terminal_run_reconciliation?(run.step)
        next if retry_until_failure_superseded_by_later_success?(run.step)
        # Shared with AutoRetryJob's budget-exempt skip (F44, F45).
        next if AutoRetryAttempt.branch_rewritten_since?(run.job, run)
        definition = work_definition_for(run.workflow)
        next if definition&.child? && definition.manages_own_job_lifecycle?

        retryable_worker_failure = run.agent_outcome == AutoRetryAttempt::WORKER_DIED_CLASSIFICATION ||
          run.run_failure_classification&.classification == AutoRetryAttempt::WORKER_DIED_CLASSIFICATION
        next unless retryable_worker_failure

        if run.provider_session_metadata.present?
          issue(
            kind: :resumable_agent_session_present,
            severity: :info,
            affected_ids: ids_for(run),
            safe_to_auto_repair: true,
            recommended_repair_action: "resume_failed_step",
            evidence: run_evidence(run).merge(session_id: run.provider_session_metadata.session_id),
            explanation: "Run ##{run.id} failed after an agent session was captured and can be resumed."
          )
        else
          issue(
            kind: :resumable_agent_session_missing,
            severity: :warning,
            affected_ids: ids_for(run),
            safe_to_auto_repair: false,
            recommended_repair_action: "retry_as_new_workflow",
            evidence: run_evidence(run).merge(live_session_id: run.live_session_id),
            explanation: "Run ##{run.id} appears retryable, but no resumable agent session is stored."
          )
        end
      end
    end

    # A stacked Job whose pr_open failed on the stack base barrier has no PR,
    # so no PR-driven path will touch it again. When the combined tree failed
    # validation without the repair branch, or the parent it was waiting for
    # has since moved or landed, re-drive its pr_open (StackedPublicationRedrive).
    # Each re-drive leaves a newer Run, so a re-drive that fails again is
    # judged afresh rather than re-driven in a loop.
    def classify_stranded_stacked_publications
      runs.select(&:failed?).filter_map do |run|
        candidate = stranded_stacked_publication_for(run)
        next unless candidate
        next if repeated_failure_circuit_open?(run)

        issue(
          kind: :stranded_stacked_publication,
          severity: :warning,
          affected_ids: ids_for(run),
          safe_to_auto_repair: true,
          recommended_repair_action: "redrive_stacked_publication",
          evidence: run_evidence(run).merge(
            reason: candidate.reason.to_s,
            classification: run.run_failure_classification&.classification,
            error_class: run.run_diagnostic&.error_class,
            parent_job_id: run.job&.parent_job_id,
            effective_base_branch: run.job&.effective_base_branch
          ),
          explanation: "#{job_label(run.job)} has no PR and its pr_open failed on the stack base barrier " \
                       "(#{candidate.reason.to_s.humanize(capitalize: false)}); nothing else will re-drive it."
        )
      end
    end

    def stranded_stacked_publication_for(run)
      @stranded_stacked_publications ||= {}
      return @stranded_stacked_publications[run.id] if @stranded_stacked_publications.key?(run.id)

      @stranded_stacked_publications[run.id] =
        if run.failed? && run.step&.kind == "pr_open" && run.job&.open? &&
           latest_workflow_run?(run) && failed_run_still_controls_step?(run) &&
           !step_needs_terminal_run_reconciliation?(run.step)
          candidate = StackedPublicationRedrive.candidate(run.job)
          candidate if candidate&.run&.id == run.id
        end
    end

    def classify_retryable_failures
      runs.select(&:failed?).filter_map do |run|
        next if run.job&.closed?
        # A later iteration of the same loop moved on past this failure: the
        # retry it would plan is always skipped as superseded (F22), and that
        # skip spends budget, so planning it every pass only burned the budget.
        # A unit whose remediation rebuilds it (a merge train) is the exception:
        # its rebuild keys off an earlier iteration and is no such retry.
        next if run.step&.superseded_by_later_loop_iteration? && !rebuilds_unit?(run)
        # Re-driven as a stranded stacked publication instead; the retry
        # ladder would only replay the same failure.
        next if stranded_stacked_publication_for(run)
        # Every retry this issue can plan refuses an active Workflow, so while
        # the Workflow is still queued or running (e.g. a grade loop handling
        # its own failed graders) the plan could only ever be skipped.
        next if run.workflow&.queued? || run.workflow&.running?
        # A succeeded Workflow has nothing left to retry: its failed Steps are
        # history (e.g. an earlier grade round), and every retry this issue can
        # plan refuses a Workflow that is not failed.
        next if run.workflow&.succeeded?
        next unless latest_workflow_run?(run) || repair_failure_still_needs_validation?(run)
        next unless failed_run_still_controls_step?(run)
        next if step_needs_terminal_run_reconciliation?(run.step)
        next if retry_until_failure_superseded_by_later_success?(run.step)
        next if try_branch_failure_superseded_by_recovery?(run)
        next if recoverable_branch_divergence?(run)
        next if branch_divergence_recovered_by_current_pr_branch?(run.workflow)
        next if repeated_failure_circuit_open?(run)
        definition = work_definition_for(run.workflow)
        next if definition&.suppresses_layered_auto_repair?
        next if definition&.child? && definition.manages_own_job_lifecycle?

        classification = effective_failure_classification(run)
        next if classification.nil?
        next unless classification.retryable || provider_quota_classification?(classification)
        # The retry this failure called for already ran. Every plan the issue
        # can make is refused for a Run that has a performed attempt, so
        # planning one each pass is pure churn: a failed repair Workflow whose
        # retry was still being worked by a newer Workflow was planned and
        # skipped every minute for a night.
        next if retry_already_performed_for_run?(run)
        # Every plan is refused while the Workflow has a pending attempt
        # (RepairExecutor#auto_retry_blocker_for). A pending attempt always has
        # a job that runs or skips it (AutoRetryAttempt#enqueue_retry_job!,
        # AutoRetryJob's redelivery), so this waits for it instead of planning
        # a refused retry every pass (F171).
        next if run.workflow&.auto_retry_attempts&.pending&.exists?

        issue(
          kind: :retryable_run_failure,
          severity: :warning,
          affected_ids: ids_for(run),
          safe_to_auto_repair: true,
          recommended_repair_action: "plan_retry",
          retry_after: retry_after_for(run, classification),
          evidence: run_evidence(run).merge(
            classification: classification.classification,
            retryable: classification.retryable,
            confidence: classification.confidence,
            reason: classification.reason,
            step_repair_semantics: step_repair_semantics(run.step)
          ),
          explanation: provider_quota_classification?(classification) ?
            "Run ##{run.id} failed because the provider usage quota is exhausted." :
            "Run ##{run.id} failed with a retryable classification."
        )
      end
    end

    def rebuilds_unit?(run)
      Remediation::Resolver.call(step: run.step, workflow: run.workflow).rebuild_unit?
    rescue ArgumentError
      false
    end

    def classify_repeated_failure_circuits
      runs.select(&:failed?).filter_map do |run|
        next if run.job&.closed?
        next unless latest_workflow_run?(run) || repair_failure_still_needs_validation?(run)
        next unless failed_run_still_controls_step?(run)
        next if step_needs_terminal_run_reconciliation?(run.step)
        next if retry_until_failure_superseded_by_later_success?(run.step)
        next if try_branch_failure_superseded_by_recovery?(run)
        next if recoverable_branch_divergence?(run)
        next if branch_divergence_recovered_by_current_pr_branch?(run.workflow)

        result = repeated_failure_circuit_for(run)
        next unless result.open?

        WorkEngine::RepeatedFailureCircuit.new(run: run).log_open_circuit!(result)

        issue(
          kind: :repeated_failure_circuit_open,
          severity: :error,
          affected_ids: ids_for(run),
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_review_repeated_failure_circuit",
          evidence: run_evidence(run).merge(
            fingerprint: result.fingerprint,
            streak_count: result.streak_count,
            threshold: WorkEngine::RepeatedFailureCircuit::THRESHOLD,
            app_revision: result.app_revision,
            error_class: result.error_class,
            error_message: result.error_message,
            top_stack_frames: result.top_stack_frames
          ),
          explanation: "Run ##{run.id} has failed with the same exception fingerprint #{result.streak_count} times in a row on the same app revision."
        )
      end
    end

    def classify_branch_divergence
      runs.select(&:failed?).filter_map do |run|
        next if run.job&.closed?
        next if step_needs_terminal_run_reconciliation?(run.step)
        next if retry_until_failure_superseded_by_later_success?(run.step)
        next unless branch_diverged_pr_open_run?(run)

        workflow = run.workflow
        job = run.job
        divergence = workflow&.artifact("branch_divergence").presence
        next if workflow&.artifact("branch_divergence_recovery").present?
        # A force-push (or other) recovery is already queued for this exact
        # divergence -- do not also plan a competing retry_workflow while it
        # is in flight. Recovery clears this artifact on completion (success
        # or failure), so a genuinely failed recovery attempt still leaves
        # retry_workflow free to run on the next pass.
        next if workflow&.artifact("branch_divergence_recovery_pending").present?

        latest = latest_workflow_for_job(job)
        retryable = retry_from_current_pr_branch_applies?(job, workflow, divergence, latest: latest)
        next unless retryable || divergence_current_pr_head?(job, divergence)

        if retryable
          issue(
            kind: :branch_diverged_pr_open,
            severity: :warning,
            affected_ids: ids_for(run),
            safe_to_auto_repair: true,
            recommended_repair_action: "retry_workflow",
            evidence: run_evidence(run).merge(
              classification: run.run_failure_classification&.classification,
              branch_divergence: divergence,
              current_pr_head_sha: current_pr_head_sha(job)
            ),
            explanation: "Run ##{run.id} failed because the PR branch changed; retrying as a new workflow preserves the current PR branch."
          )
        else
          issue(
            kind: :stale_branch_diverged_workflow,
            severity: :info,
            affected_ids: ids_for(run),
            safe_to_auto_repair: true,
            recommended_repair_action: "discard_superseded_branch_output",
            evidence: run_evidence(run).merge(
              classification: run.run_failure_classification&.classification,
              branch_divergence: divergence,
              current_pr_head_sha: current_pr_head_sha(job),
              latest_workflow_id: latest&.id,
              latest_workflow_state: latest&.state
            ),
            explanation: "Workflow ##{workflow.id} has stale branch-diverged output; the current PR branch is already at the protected remote SHA."
          )
        end
      end
    end

    def classify_nonretryable_failures
      runs.select(&:failed?).filter_map do |run|
        next if run.job&.closed?
        next if stranded_stacked_publication_for(run)
        next unless latest_workflow_run?(run)
        next if step_needs_terminal_run_reconciliation?(run.step)
        next if run.step&.superseded_retry_until_failure?
        next if retry_until_failure_superseded_by_later_success?(run.step)
        next if try_branch_failure_superseded_by_recovery?(run)
        next if failure_consumed_by_live_loop?(run)
        next if recoverable_branch_divergence?(run)
        next if branch_divergence_recovered_by_current_pr_branch?(run.workflow)
        next if repeated_failure_circuit_open?(run)

        classification = effective_failure_classification(run)
        next if classification.nil?
        next if provider_quota_classification?(classification)

        nonretryable = classification.retryable == false || NONRETRYABLE_CLASSIFICATIONS.include?(classification.classification)
        next unless nonretryable
        next if stale_publication_divergence?(run, classification)

        issue(
          kind: :nonretryable_semantic_git_failure,
          severity: :error,
          affected_ids: ids_for(run),
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_review_failure",
          evidence: run_evidence(run).merge(
            classification: classification.classification,
            retryable: classification.retryable,
            confidence: classification.confidence,
            reason: classification.reason
          ),
          explanation: "Run ##{run.id} failed with a nonretryable semantic or git classification."
        )
      end
    end

    def stale_publication_divergence?(run, classification)
      return false unless classification.classification == "git_non_fast_forward"

      workflow = run.step&.workflow
      return false unless workflow
      return true if workflow.artifact("retry_cancelled_reason") == "superseded"
      return true if workflow.artifact("superseded_publication").present?

      workflow.superseded_by_newer_successful_publication?
    end

    def try_branch_failure_superseded_by_recovery?(run)
      step = run.step
      workflow = run.workflow
      return false unless step&.failed?
      return false unless workflow&.running?
      return false unless step.details.to_h["try_branch_expanded"]

      workflow.steps
        .where("position > ?", step.position)
        .where.not(state: Step::TERMINAL_STATES)
        .exists?
    end

    # A failed check inside a retry_until loop -- grader_collect failing on a
    # real test failure -- is the loop's input, not an unhandled failure: the
    # dispatcher has already materialized the next iteration (repair, then
    # regrade) behind it, or expanded the loop's declared failure branch.
    # While the workflow is running and that work has not finished, the
    # failure is owned by the loop, and reporting it for operator review on
    # every pass was false signal that only went away once a later iteration
    # succeeded.
    #
    # A failure nothing can consume still reads as one: the workflow is
    # failed or blocked, or every later Step of the loop is already terminal
    # (the later failure is then the one to review).
    def failure_consumed_by_live_loop?(run)
      step = run.step
      workflow = run.workflow
      return false unless step&.failed?
      return false unless workflow&.running?
      return false if step.loop_id.blank?

      later = steps_for_workflow(workflow).select do |candidate|
        candidate.position.to_i > step.position.to_i &&
          !Step::TERMINAL_STATES.include?(candidate.state)
      end
      return later.any? if step.details.to_h["retry_until_failure_branch_expanded"]

      later.any? do |candidate|
        candidate.loop_id == step.loop_id && candidate.iteration.to_i > step.iteration.to_i
      end
    end

    def classify_cleanup_blockers
      workflows.select { |workflow| %w[succeeded failed cancelled blocked].include?(workflow.state) }.filter_map do |workflow|
        next if workflow.cleaned_up_at.present?
        next unless workflow_live_descendants?(workflow)
        next if workflow.terminal_cleanup_active_descendants?

        issue(
          kind: :cleanup_blocked_by_active_descendants,
          severity: :warning,
          affected_ids: ids_for(workflow),
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_review_active_descendants",
          evidence: workflow_evidence(workflow).merge(
            active_step_ids: workflow.projected_active_step_ids,
            active_run_ids: workflow.runs.active.pluck(:id)
          ),
          explanation: "Workflow ##{workflow.id} is terminal but still has active descendants that prevent workspace cleanup."
        )
      end
    end

    def classify_workspace_prune_risks
      cutoff = now - (WorkflowWorkspacePruneJob::RETAIN_AFTER_FAILURE - 1.day)
      workflows.filter_map do |workflow|
        next unless workflow.failed?
        next if workflow.cleaned_up_at.present?
        next unless workflow.finished_at.present? && workflow.finished_at < cutoff

        issue(
          kind: :workflow_workspace_prune_risk,
          severity: :warning,
          affected_ids: ids_for(workflow),
          safe_to_auto_repair: false,
          recommended_repair_action: "retry_or_archive_before_workspace_prune",
          evidence: workflow_evidence(workflow).merge(
            finished_at: workflow.finished_at&.iso8601,
            prune_after: (workflow.finished_at + WorkflowWorkspacePruneJob::RETAIN_AFTER_FAILURE).iso8601
          ),
          explanation: "Workflow ##{workflow.id} failed and its workspace is close to the retention cutoff."
        )
      end
    end

    def classify_runaway_protected_jobs
      jobs.filter_map do |job|
        next unless job.runaway_protection.present?

        issue(
          kind: :runaway_protection_active,
          severity: :warning,
          affected_ids: ids_for(job).merge(workflow_ids: [ latest_workflow_for_job(job)&.id ]),
          safe_to_auto_repair: false,
          recommended_repair_action: "operator_clear_runaway_protection",
          evidence: {
            job_state: job.state,
            runaway_protection: job.runaway_protection,
            runaway_protection_at: job.runaway_protection_at&.iso8601,
            total_workflows: job.workflows_since_latest_reopen.count,
            latest_workflow_id: latest_workflow_for_job(job)&.id,
            latest_workflow_state: latest_workflow_for_job(job)&.state
          },
          explanation: "#{job_label(job)} has runaway protection active (#{job.runaway_protection}); automatic retries are blocked until the operator manually retries."
        )
      end
    end

    def snapshot
      Snapshot.new(
        source: source,
        captured_at: now,
        job_ids: jobs.map(&:id),
        workflow_ids: workflows.map(&:id),
        step_ids: steps.map(&:id),
        run_ids: runs.map(&:id),
        work_intent_ids: work_intents.map(&:id),
        work_unit_ids: work_units.map(&:id),
        solid_queue_available: solid_queue[:available],
        solid_queue_jobs: solid_queue[:jobs],
        solid_queue_processes: solid_queue[:processes],
        solid_queue_pauses: solid_queue[:pauses],
        spawned_process_ids: PerformanceLogging.phase("work_engine.reconciler.snapshot_spawned_processes") {
          spawned_process_ids_for(runs.map(&:id), workflows.map(&:id))
        },
        instance_version_ids: PerformanceLogging.phase("work_engine.reconciler.snapshot_instance_versions") { InstanceVersion.fresh.pluck(:id) },
        main_health: PerformanceLogging.phase("work_engine.reconciler.snapshot_main_health") { repositories.index_with(&:main_health).transform_keys(&:slug) },
        rate_limits: PerformanceLogging.phase("work_engine.reconciler.snapshot_rate_limits") { ProviderCircuitBreaker.open_circuits(now: now, include_logs: false) },
        workspaces: PerformanceLogging.phase("work_engine.reconciler.snapshot_workspaces") {
          workflows.to_h { |workflow| [ workflow.id, workspace_snapshot_for(workflow) ] }
        }
      )
    end

    def capture_solid_queue
      PerformanceLogging.phase("work_engine.reconciler.capture_solid_queue") do
        root_ids = PerformanceLogging.phase("work_engine.reconciler.solid_queue_root_run_ids") { solid_queue_root_run_ids }
        return empty_solid_queue_snapshot if root_ids.empty?

        jobs = PerformanceLogging.phase("work_engine.reconciler.solid_queue_run_jobs") do
          scope = SolidQueue::Job
            .where(class_name: "RunJob")
            .where(finished_at: nil)
            .select(:id, :arguments, :queue_name, :priority, :created_at, :updated_at, :finished_at)
          if (root_run_created_at_floor = oldest_root_run_created_at(root_ids)&.advance(hours: -1))
            scope = scope.where(created_at: root_run_created_at_floor..)
          end
          SolidQueueRunJobQuery.matching_any(scope: scope, run_ids: root_ids).to_a
        end
        # MySQL applies the root-Run filter above before materializing queue
        # jobs. Resolve the ids again here for the SQLite fallback and as a
        # defensive check before fanning out. The discarded share is not
        # marginal: a failed SolidQueue job keeps finished_at NULL forever, so
        # production has accumulated thousands of irrelevant unfinished rows.
        # Passing those ids into the execution-table queries also makes one
        # query scan a large failed-executions table for rows nobody reads.
        root_run_id_by_job_id = PerformanceLogging.phase("work_engine.reconciler.solid_queue_scope", count: jobs.size) do
          jobs.each_with_object({}) do |job, acc|
            root_run_id = run_id_from_solid_queue_arguments(job.arguments)
            next if root_ids.any? && !root_ids.include?(root_run_id)

            acc[job.id] = root_run_id
          end
        end
        jobs = jobs.select { |job| root_run_id_by_job_id.key?(job.id) }
        solid_queue_job_ids = jobs.map(&:id)
        # Each table is read in its own query, and SolidQueue moves a job
        # forward between them atomically: scheduled or blocked -> ready ->
        # claimed -> failed. Read them in that order, so a move between two
        # reads lands in a table not read yet and the job is seen at least
        # once. Reading ready first missed every job promoted from scheduled
        # or blocked mid-snapshot, and called it orphaned however old it was
        # (formal/SyrusModel/QueueExecution.lean, `flow_order_sees_every_move`).
        scheduled_by_job_id = PerformanceLogging.phase("work_engine.reconciler.solid_queue_scheduled", count: solid_queue_job_ids.size) do
          solid_queue_job_ids.empty? ? {} : SolidQueue::ScheduledExecution.where(job_id: solid_queue_job_ids).select(:job_id, :scheduled_at).index_by(&:job_id)
        end
        # RunJob is concurrency-limited per Job: a second Run's job waits here
        # until the semaphore frees, and SolidQueue's dispatcher promotes it.
        blocked_job_ids = PerformanceLogging.phase("work_engine.reconciler.solid_queue_blocked", count: solid_queue_job_ids.size) do
          solid_queue_job_ids.empty? ? Set.new : SolidQueue::BlockedExecution.where(job_id: solid_queue_job_ids).pluck(:job_id).to_set
        end
        ready_job_ids = PerformanceLogging.phase("work_engine.reconciler.solid_queue_ready_ids", count: solid_queue_job_ids.size) do
          solid_queue_job_ids.empty? ? Set.new : SolidQueue::ReadyExecution.where(job_id: solid_queue_job_ids).pluck(:job_id).to_set
        end
        claimed_by_job_id = PerformanceLogging.phase("work_engine.reconciler.solid_queue_claimed", count: solid_queue_job_ids.size) do
          solid_queue_job_ids.empty? ? {} : SolidQueue::ClaimedExecution.where(job_id: solid_queue_job_ids).select(:job_id, :process_id, :created_at).index_by(&:job_id)
        end
        failed_at_by_job_id = PerformanceLogging.phase("work_engine.reconciler.solid_queue_failed", count: solid_queue_job_ids.size) do
          solid_queue_job_ids.empty? ? {} : SolidQueue::FailedExecution.where(job_id: solid_queue_job_ids).pluck(:job_id, :created_at).to_h
        end
        running_root_run_ids = runs.select(&:running?).map(&:id).to_set
        parsed = PerformanceLogging.phase("work_engine.reconciler.solid_queue_parse") do
          jobs.filter_map do |job|
            # Already resolved and scoped above; `jobs` holds only what survived.
            root_run_id = root_run_id_by_job_id[job.id]

            claim = claimed_by_job_id[job.id]
            scheduled = scheduled_by_job_id[job.id]
            {
              id: job.id,
              root_run_id: root_run_id,
              queue_name: job.queue_name,
              priority: job.priority,
              created_at: job.created_at,
              updated_at: job.updated_at,
              finished_at: job.finished_at,
              ready: ready_job_ids.include?(job.id),
              claimed: claim.present?,
              claimed_at: claim&.created_at,
              process_id: claim&.process_id,
              scheduled: scheduled.present?,
              scheduled_at: scheduled&.scheduled_at,
              blocked: blocked_job_ids.include?(job.id),
              failed: failed_at_by_job_id.key?(job.id),
              failed_at: failed_at_by_job_id[job.id],
              error: nil
            }
          end
        end
        failed_error_job_ids = parsed.filter_map { |job| job[:id] if job[:failed] && running_root_run_ids.include?(job[:root_run_id]) }
        if failed_error_job_ids.any?
          error_by_job_id = PerformanceLogging.phase("work_engine.reconciler.solid_queue_failed_errors", count: failed_error_job_ids.size) do
            SolidQueue::FailedExecution.where(job_id: failed_error_job_ids).pluck(:job_id, :error).to_h
          end
          parsed.each { |job| job[:error] = error_by_job_id[job[:id]] if error_by_job_id.key?(job[:id]) }
        end

        {
          available: true,
          jobs: parsed,
          processes: PerformanceLogging.phase("work_engine.reconciler.solid_queue_processes") {
            SolidQueue::Process.all.map { |process| { id: process.id, hostname: process.hostname, last_heartbeat_at: process.last_heartbeat_at } }
          },
          pauses: PerformanceLogging.phase("work_engine.reconciler.solid_queue_pauses") {
            SolidQueue::Pause.all.map { |pause| { id: pause.id, queue_name: pause.queue_name, created_at: pause.created_at } }
          }
        }
      end
    rescue ActiveRecord::StatementInvalid, NameError
      { available: false, jobs: [], processes: [], pauses: [] }
    end

    def empty_solid_queue_snapshot
      {
        available: true,
        jobs: [],
        processes: PerformanceLogging.phase("work_engine.reconciler.solid_queue_processes") {
          SolidQueue::Process.all.map { |process| { id: process.id, hostname: process.hostname, last_heartbeat_at: process.last_heartbeat_at } }
        },
        pauses: PerformanceLogging.phase("work_engine.reconciler.solid_queue_pauses") {
          SolidQueue::Pause.all.map { |pause| { id: pause.id, queue_name: pause.queue_name, created_at: pause.created_at } }
        }
      }
    end

    def solid_queue_for_run(run)
      return nil unless solid_queue[:available]

      solid_queue[:jobs].find { |job| job[:root_run_id] == run.id }
    end

    # Whether a live worker holds a queue claim executing this Run. Besides
    # the Run's own job, an inline-chained Run executes inside the RunJob of
    # the workflow-mate that finished before it (RunJob drives the chain
    # depth-first), so a live claim whose root Run has already finished is
    # this Run's worker. A root Run that is still running is executing
    # itself, not this Run: a running sibling's claim never counts, and a
    # distributed parallel Run only ever runs in its own job
    # (formal/SyrusModel/WorkerEvidence.lean).
    def solid_queue_execution_live?(run)
      return false unless solid_queue[:available]

      live = ->(sq) { sq[:claimed] && !sq[:failed] && solid_queue_process_live?(sq[:process_id]) }
      direct = solid_queue[:jobs].select { |sq| sq[:root_run_id] == run.id }
      return true if direct.any?(&live)
      return false if run.distributed_parallel_run?

      driving = (solid_queue_jobs_for_run(run) - direct).select(&live)
      return false if driving.empty?

      Run.where(id: driving.map { |sq| sq[:root_run_id] }).where.not(state: %w[queued running]).exists?
    end

    # A sequential chain can execute a later Step's Run inside an earlier
    # Run's RunJob, so a workflow-mate's job counts as this Run's. Parallel
    # distributed Runs (fan-out graders) are each enqueued on their own and
    # never execute a sibling: counting a sibling's live claim hid a grader
    # that had lost its RunJob for as long as any other grader kept running.
    def solid_queue_jobs_for_run(run)
      return [] unless solid_queue[:available]

      direct, workflow = solid_queue[:jobs].partition { |job| job[:root_run_id] == run.id }
      return direct if run.distributed_parallel_run?

      workflow_run_ids = workflow_root_run_ids(run.workflow)
      (direct + workflow.select { |job| workflow_run_ids.include?(job[:root_run_id]) }).uniq { |job| job[:id] }
    end

    # Two indexed lookups unioned in Ruby, not one OR'd relation.
    #
    # `where(run_id: ...).or(where(workflow_id: ...))` reads better but MySQL
    # will not combine the run_id and workflow_id indexes for it, so the OR
    # degrades to a full scan of spawned_processes — 382k rows and 375MB on
    # production. Measured there: the OR form took 127.4 seconds; the same two
    # predicates queried separately took 0.99ms and 0.80ms.
    def spawned_process_ids_for(run_ids, workflow_ids)
      by_run = run_ids.empty? ? [] : SpawnedProcess.where(run_id: run_ids).pluck(:id)
      by_workflow = workflow_ids.empty? ? [] : SpawnedProcess.where(workflow_id: workflow_ids).pluck(:id)

      (by_run | by_workflow).sort
    end

    def solid_queue_root_run_ids
      workflow_ids = workflows.map(&:id)
      return runs.map(&:id).to_set if workflow_ids.empty?

      step_ids = Step.where(workflow_id: workflow_ids).select(:id)
      Run.where(step_id: step_ids).pluck(:id).to_set
    end

    def oldest_root_run_created_at(root_ids)
      ids = Array(root_ids).compact
      return nil if ids.empty?

      Run.where(id: ids).minimum(:created_at)
    end

    # A workflow-mate's RunJob counts as this Run's because it can drive the
    # Run inline. A failed SolidQueue job is never finished, so without this a
    # mate's job that failed before this Run was even created was blamed for
    # it on every pass: the Run was re-enqueued again and again, and never
    # reached the repeated-failure limit, which counts only its own jobs.
    def failed_before_run_existed?(sq, run)
      sq[:failed] && sq[:root_run_id] != run.id && sq[:failed_at].present? && sq[:failed_at] < run.created_at
    end

    def queue_job_can_progress?(sq)
      return false if sq[:failed]
      return true if sq[:scheduled] && !dead_worker_queue?(sq[:queue_name])
      return true if sq[:blocked] && !dead_worker_queue?(sq[:queue_name])
      return true if sq[:ready] && !sq[:claimed] && !dead_worker_queue?(sq[:queue_name])
      return false if wedged_queue_claim?(sq)
      return true if sq[:claimed] && solid_queue_process_live?(sq[:process_id])

      false
    end

    def stale_queue_claim?(sq)
      sq[:claimed] && older_than?(sq[:claimed_at], QUEUE_STARVATION_AFTER) && !solid_queue_process_live?(sq[:process_id])
    end

    # An unfinished SolidQueue job carrying no execution row at all -- not
    # ready, not claimed, not scheduled, not blocked, not failed -- is invisible to every
    # worker. Nothing will claim it and nothing will mark it failed, so unlike
    # a stalled claim it is not slow, it is unreachable, and the Run behind it
    # waits forever. Seen in production on two Runs whose jobs had lost their
    # ready rows, one of them queued for twelve and a half hours.
    #
    # The snapshot reads each execution table in its own query, so a job
    # moving between states during the scan -- a delayed job promoted from
    # scheduled to ready, a claim landing between the ready and claimed reads
    # -- can look execution-less for one pass. Production flagged and
    # re-enqueued jobs created the same second, one of which then started on
    # its own. A real orphan is old; require the job to have sat a while.
    ORPHANED_QUEUE_JOB_GRACE = 2.minutes

    # Failed RunJob executions for one Run after which re-enqueueing it stops
    # and the Run is failed with the crash (queued_run_repeated_queue_execution_failure).
    REPEATED_QUEUE_EXECUTION_FAILURE_LIMIT = 3

    # How long a never-started grader may hold open a grader_collect whose
    # verdict a failed required sibling has already settled
    # (queued_grader_starving_failed_collect).
    STARVED_GRADER_AFTER_FAILED_SIBLING = 20.minutes

    def orphaned_queue_job?(sq)
      return false unless !sq[:ready] && !sq[:claimed] && !sq[:scheduled] && !sq[:blocked] && !sq[:failed]

      changed_at = [ sq[:created_at], sq[:updated_at] ].compact.max
      older_than?(changed_at, ORPHANED_QUEUE_JOB_GRACE)
    end

    def host_admission_deferral_budget_exhausted?(run)
      workflow = run.workflow
      return false unless workflow&.worker_storage_key.present?
      # Not pinned: a distributed grader never runs on the Workflow's storage.
      return false if run.distributed_parallel_run?

      admission = workflow.artifact("run_host_admission").to_h
      admission["run_id"].to_i == run.id &&
        admission["deferral_count"].to_i >= RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET
    end

    def healthy_reenqueue_loop?(run, sqs)
      workflow = run.workflow
      return false unless workflow&.worker_storage_key.present?
      return false unless older_than?(run.updated_at, HEALTHY_REENQUEUE_LOOP_AFTER)
      return false unless workflow.updated_at.present? && run.updated_at.present?
      return false unless workflow.updated_at > run.updated_at + QUEUE_STARVATION_AFTER
      return false unless sqs.any? { |sq| queue_job_can_progress?(sq) }

      true
    end

    # Held far too long to be making progress, whatever the heartbeat says.
    # stale_queue_claim? above answers "the worker is gone"; this answers "the
    # worker is there and the work is not moving", which no other check asked.
    def wedged_queue_claim?(sq)
      sq[:claimed] && older_than?(sq[:claimed_at], WEDGED_QUEUE_CLAIM_AFTER)
    end

    def dead_resume_queue?(queue_name)
      queue_name = queue_name.to_s
      return false unless queue_name.start_with?("resume-")

      !InstanceVersion.worker_queue_live?(queue_name)
    end

    def dead_worker_queue?(queue_name)
      queue_name = queue_name.to_s
      return false unless queue_name.start_with?("resume-", "worker-")

      !InstanceVersion.worker_queue_live?(queue_name)
    end

    def workspace_snapshot_for(workflow)
      path = WorkflowWorkspace.path_for(workflow)
      if WorkflowWorkspace.remote_owner_may_hold_workspace?(workflow)
        return {
          path: path.to_s,
          exists: true,
          inspected: false,
          worker_hostname: workflow.worker_hostname,
          worker_storage_key: workflow.worker_storage_key
        }
      end

      {
        path: path.to_s,
        exists: File.directory?(path),
        inspected: true,
        worker_hostname: workflow.worker_hostname,
        worker_storage_key: workflow.worker_storage_key
      }
    end

    def solid_queue_process_live?(process_id)
      return false if process_id.blank?

      solid_queue[:processes].any? do |process|
        process[:id] == process_id && process[:last_heartbeat_at].present? && process[:last_heartbeat_at] > 2.minutes.ago
      end
    end

    def run_id_from_solid_queue_arguments(arguments)
      payload = arguments.is_a?(String) ? JSON.parse(arguments) : arguments
      payload&.dig("arguments")&.first.to_i
    rescue JSON::ParserError, TypeError
      nil
    end

    def workflow_root_run_ids(workflow)
      return Set.new unless workflow

      Run.where(step_id: workflow.steps.select(:id)).pluck(:id).to_set
    end

    def queued_without_first_run?(workflow)
      first = workflow.first_step
      first&.queued? && !first.runs.exists?
    end

    def workflow_has_active_descendants?(workflow)
      workflow.active_descendants?
    end

    # Classification reads one coherent snapshot before any repair executes.
    # Workflow#live_descendants? performs several database existence checks;
    # multiple classifiers asking the same question should share that answer
    # instead of repeating those checks for every Workflow.
    def workflow_live_descendants?(workflow)
      @workflow_live_descendants ||= {}
      @workflow_live_descendants.fetch(workflow.id) do
        @workflow_live_descendants[workflow.id] = workflow.live_descendants?
      end
    end

    def orphaned_failed_step(workflow)
      failed_steps = workflow.steps
        .select(&:failed?)
        .reject(&:superseded_retry_until_failure?)
        .reject(&:superseded_try_branch_failure?)
        .reject(&:superseded_by_later_loop_iteration?)
        .reject { |step| advances_past_failure?(step) }
      return nil if failed_steps.empty?
      return nil if workflow_live_descendants?(workflow)

      failed_steps.max_by { |step| [ step.position || -1, step.id || -1 ] }
    end

    # A kind whose failure policy is to advance (graders, preflight graders,
    # formatters) failing is an outcome its collector judges, not a stalled
    # Workflow. Between two preflight waves a main-branch repair has nothing
    # running, so treating such a failure as orphaned failed the Workflow with
    # a hundred graders still queued -- before its collector could re-run
    # infrastructure failures or hand real ones to the repair agent. A
    # hand-off that really stalls still surfaces as a queued Step without a Run.
    def advances_past_failure?(step)
      Step::Kind.remediation_for(step.kind)&.action == :advance
    rescue ArgumentError
      false
    end

    def failed_step_repair_action(step)
      if StepDispatcher.loop_iteration_budget_remaining?(step)
        "continue_loop_iteration_from_failed_step"
      else
        "fail_workflow_from_failed_step"
      end
    end

    def runs_for_step_reconciliation(step)
      scoped = runs.select { |run| run.step_id == step.id }
      return scoped if scoped.any? { |run| run.queued? || run.running? || run.failed? || run.cancelled? }

      # scoped_runs skips succeeded runs during broad scans. A worker can still
      # die after a Run succeeds but before the Step transition is persisted, so
      # fetch this running Step's complete run set for the narrow repair check.
      step.runs.to_a
    end

    def step_needs_terminal_run_reconciliation?(step)
      return false unless step&.running? || (step&.queued? && step.workflow&.running?)
      return false if pending_in_place_step_retry?(step)

      step_runs = runs.select { |run| run.step_id == step.id }
      step_runs.any? && step_runs.all?(&:terminal?)
    end

    def pending_in_place_step_retry?(step)
      AutoRetryAttempt.pending_in_place_step_retry_for?(step)
    end

    def review_gate_for_step(step)
      Step::Kind.review_gate_for(step.details.to_h["panel_review_kind"].presence || step.kind)
    rescue ArgumentError
      nil
    end

    def review_loop_node_for(step)
      review_kind = step.details.to_h["panel_review_kind"].presence || step.kind
      Array(step.workflow.chain_template).find do |node|
        node["type"] == "loop" &&
          Array(node["steps"]).map(&:to_s).last == review_kind
      end
    end

    def review_loop_successor_materialized?(workflow, step)
      workflow.steps.any? do |candidate|
        candidate.loop_id == step.loop_id &&
          candidate.iteration == step.iteration + 1
      end
    end

    # A Run no live worker can take gets no RunJob: Run#enqueue_run_job records
    # a start block and schedules a WorkflowPhaseAdmissionJob instead, which
    # these RunJob-only queue checks cannot see. Until that block's check is
    # due the Run is waiting, not lost; re-enqueueing it only blocked it again.
    def run_start_blocked?(run, workflow)
      return false unless start_blocked?(workflow)

      blocked_step_id = start_block_details(workflow).to_h["step_id"]
      blocked_step_id.blank? || blocked_step_id.to_i == run.step_id
    end

    def start_blocked?(workflow)
      reason = start_block_reason(workflow)
      return false if reason.blank?
      return false if start_blocked_check_due?(workflow)

      current_start_block_active?(workflow, reason)
    end

    def start_blocked_check_due?(workflow)
      next_check_at = start_block_next_check_at(workflow)
      return next_check_at <= now if next_check_at.present?

      missing_start_block_check_retryable?(workflow)
    end

    def missing_start_block_check_retryable?(workflow)
      reason = start_block_reason(workflow)

      admission_block_reason?(reason) || resource_admission_block_reason?(reason)
    end

    def stale_dependency_start_block?(workflow)
      start_block_reason(workflow).to_s.in?([
        StepDispatcher::STACK_BLOCK_REASON,
        StepDispatcher::WITHDRAWN_APPROVAL_BLOCK_REASON,
        "stack_dependencies_not_ready"
      ]) &&
        !start_blocked_check_due?(workflow) &&
        stack_ready_for_start?(workflow)
    end

    # The dispatcher sets stack blocks from JobStackResolver, which can still
    # say "not ready" after dependencies are satisfied for execution (a
    # same-Epic parent approved without a branch to stack on). Judging the block
    # from dependencies alone made the reconciler start a Workflow the
    # dispatcher kept refusing. Resolved without a Workflow, so a fan-in stack
    # never builds a prepared base here; it reads as not ready yet.
    def stack_ready_for_start?(workflow)
      return false unless workflow.job.dependencies_satisfied_for_execution?

      JobStackResolver.new(workflow.job).resolve!(apply: false).ready?
    end

    # Work that is deliberately waiting its turn behind other work -- an Epic
    # runs one child at a time, an Epic-wide workflow or an urgent Job holds
    # the line -- is neither a dependency problem nor a main-health one, and
    # reporting it as "main health blocked" sends an operator after a red
    # main that does not exist.
    # A Workflow blocked on an agent's cannot-proceed report keeps its
    # WorkUnit -- and with it the Job lock -- on purpose, so nothing else
    # starts on that Job until an operator retries or dismisses it
    # (WorkUnits::TerminalWorkflowSync only retires units of blocked
    # auxiliary kinds). That lock is the hold, not a leak; the
    # stale_agent_blocked_workflow issue is what asks for the operator.
    def blocked_workflow_holds_its_job?(workflow)
      workflow.blocked? && !Workflow::TriggerKind.implemented_state_compatible?(workflow.trigger_kind)
    end

    def serialization_block_reason?(reason)
      [
        StepDispatcher::EPIC_SIBLING_BLOCK_REASON,
        StepDispatcher::EPIC_WIDE_BLOCK_REASON,
        StepDispatcher::URGENT_BLOCK_REASON
      ].include?(reason.to_s)
    end

    def dependency_block_reason?(reason)
      %w[
        dependency_failed
        stack_dependencies_not_ready
        dependency_approval_withdrawn
        stack_fan_in_base_unavailable
        job_not_ready_for_execution
      ].include?(reason.to_s)
    end

    def current_start_block_active?(workflow, reason)
      case reason.to_s
      when StepDispatcher::MAIN_HEALTH_BLOCK_REASON, "main_branch_health"
        StepDispatcher.main_health_blocking?(workflow)
      when StepDispatcher::STACK_BLOCK_REASON,
        StepDispatcher::WITHDRAWN_APPROVAL_BLOCK_REASON,
        "stack_dependencies_not_ready"
        !stack_ready_for_start?(workflow)
      when StepDispatcher::DEPENDENCY_FAILED_BLOCK_REASON, "dependency_failed"
        workflow.job.dependencies_failed_for_execution?
      when StepDispatcher::JOB_BLOCK_REASON, "job_not_ready_for_execution"
        !workflow.job.ready_for_execution?
      when StepDispatcher::URGENT_BLOCK_REASON, "urgent_job_active"
        StepDispatcher.urgent_blocking?(workflow)
      when StepDispatcher::EPIC_WIDE_BLOCK_REASON, "epic_wide_workflow_active"
        active_epic_wide_workflow_for_job?(workflow.job)
      when StepDispatcher::EPIC_MEMBER_WORK_BLOCK_REASON
        EpicWorkflowLock.running_member_workflow_for(workflow).present?
      when StepDispatcher::EPIC_SIBLING_BLOCK_REASON, "epic_sibling_implementation_active"
        StepDispatcher.epic_sibling_blocking?(workflow)
      else
        true
      end
    end

    def eligible_main_repair_job_for_blocked_landing(workflow)
      return nil unless start_block_reason(workflow).to_s.in?([ StepDispatcher::MAIN_HEALTH_BLOCK_REASON, "main_branch_health" ])
      return nil unless workflow.job&.repository_id

      candidates = Job.approved.where(repository_id: workflow.job.repository_id).to_a
      repair_ids = candidates.select { |job| BaseBranchHealth.repair_job?(job) }.map(&:id)
      return nil if repair_ids.empty?

      LandingQueueProcessor.entries(Job.where(id: repair_ids))
                           .find(&:eligible?)
                           &.job
    end

    def start_block_reason(workflow)
      WorkUnits::StartBlock.for(workflow).reason
    end

    def start_block_details(workflow)
      WorkUnits::StartBlock.for(workflow).details
    end

    def start_block_next_check_at(workflow)
      WorkUnits::StartBlock.for(workflow).next_check_at
    end

    def superseded_ci_repair_start_block?(workflow)
      return false unless workflow.work_unit&.kind == "ci_failure" || workflow.trigger_kind == "ci_failure"
      return false unless start_block_reason(workflow).to_s == WorkUnits::Gates::CiRepairSafety::REASON

      WorkUnits::Gates::CiRepairSafety.moot_block?(
        workflow.job,
        ci_repair_start_block_kind(workflow),
        ci_repair_start_block_base_sha(workflow),
        since: workflow.created_at
      )
    end

    def ci_repair_start_block_kind(workflow)
      start_block_details(workflow).to_h["kind"].presence ||
        workflow.work_unit&.blocked_details.to_h["kind"].presence
    end

    def ci_repair_start_block_base_sha(workflow)
      start_block_details(workflow).to_h["base_sha"].presence ||
        workflow.artifact("base_sha").presence ||
        workflow.work_unit&.work_intent&.payload_artifacts.to_h["base_sha"].presence
    end

    def run_stale?(run)
      t = Run::STALE_HEARTBEAT_THRESHOLD.ago
      run.last_heartbeat_at.present? ? run.last_heartbeat_at < t : run.started_at.present? && run.started_at < t
    end

    def non_agentic_run_without_live_process?(run, live_process)
      return false if live_process
      return false if run.step&.agentic?

      true
    end

    def detached_running_run?(solid_queue_job, live_process)
      return false if live_process
      return true if solid_queue_job.nil?

      solid_queue_job[:failed] && process_pruned_error?(solid_queue_job[:error])
    end

    def process_pruned_error?(error)
      payload = error.is_a?(String) ? JSON.parse(error) : error.to_h
      payload["exception_class"] == "SolidQueue::Processes::ProcessPrunedError"
    rescue JSON::ParserError
      false
    end

    def check_after_for_running_run(heartbeat_stale:, detached_ready:, detached:, non_agentic_no_process:, last_activity_at:, terminal_orphan_process: nil)
      return nil if heartbeat_stale || detached_ready
      return terminal_orphan_process.finished_at + ORPHAN_RUN_GRACE_PERIOD if terminal_orphan_process&.finished_at
      return last_activity_at + DETACHED_WORKER_EVIDENCE_GRACE if detached && last_activity_at
      return last_activity_at + NON_AGENTIC_NO_PROCESS_GRACE if non_agentic_no_process && last_activity_at
      return last_activity_at + Run::STALE_HEARTBEAT_THRESHOLD if last_activity_at

      now + RESOURCE_CONGESTION_CHECK_AFTER
    end

    def fresh_activity?(timestamp)
      timestamp.present? && timestamp >= ORPHAN_RUN_GRACE_PERIOD.ago
    end

    def running_spawned_process_for(run)
      # Keep this as an indexed run_id lookup. Ordering by COALESCE here makes
      # MySQL abandon useful indexes; the per-run candidate set is tiny.
      SpawnedProcess.running
        .where(run_id: run.id)
        .to_a
        .select { |process| spawned_process_fresh?(process) }
        .max_by { |process| [ process.last_chunk_at || process.started_at || Time.zone.at(0), process.id || 0 ] }
    end

    def spawned_process_fresh?(process)
      timestamp = process.last_chunk_at || process.started_at
      timestamp.present? && timestamp >= SpawnedProcess::STALE_THRESHOLD.ago(now)
    end

    def terminal_spawned_process_for(run)
      SpawnedProcess.where(run_id: run.id)
        .where.not(finished_at: nil)
        .order(finished_at: :desc, id: :desc)
        .first
    end

    def orphaned_terminal_process(process)
      process if process&.outcome == "orphaned"
    end

    def terminal_orphan_process_ready?(process)
      process&.finished_at.present? && older_than?(process.finished_at, ORPHAN_RUN_GRACE_PERIOD)
    end

    def issue(kind:, severity:, evidence:, affected_ids:, safe_to_auto_repair:, recommended_repair_action:, explanation:, retry_after: nil, check_after: nil)
      Issue.new(
        kind: kind,
        severity: severity,
        evidence: evidence,
        affected_ids: affected_ids,
        safe_to_auto_repair: safe_to_auto_repair,
        recommended_repair_action: recommended_repair_action,
        retry_after: retry_after,
        check_after: check_after,
        explanation: explanation
      )
    end

    def ids_for(record)
      case record
      when Run
        { job_ids: [ record.job_id ], workflow_ids: [ record.workflow_id ], step_ids: [ record.step_id ], run_ids: [ record.id ] }
      when Step
        { job_ids: [ record.workflow.job_id ], workflow_ids: [ record.workflow_id ], step_ids: [ record.id ] }
      when Workflow
        ids = { job_ids: [ record.job_id ], workflow_ids: [ record.id ], step_ids: record.steps.map(&:id), run_ids: record.runs.pluck(:id) }
        ids[:work_unit_ids] = [ record.work_unit.id ] if record.work_unit
        ids
      when WorkUnit
        ids = { work_intent_ids: [ record.work_intent_id ], work_unit_ids: [ record.id ] }
        ids[:workflow_ids] = [ record.workflow_id ] if record.workflow_id.present?
        ids[:job_ids] = record.work_unit_members.pluck(:job_id)
        ids
      when WorkIntent
        ids = { work_intent_ids: [ record.id ] }
        ids[:job_ids] = [ record.scope_id ] if record.scope_type == "job" && record.scope_id.present?
        ids
      when Job
        { job_ids: [ record.id ] }
      else
        {}
      end
    end

    def run_evidence(run)
      {
        run_id: run.id,
        run_state: run.state,
        step_id: run.step_id,
        step_kind: run.step&.kind,
        workflow_id: run.workflow_id,
        job_id: run.job_id,
        agent_provider: run.agent_provider,
        agent_outcome: run.agent_outcome,
        started_at: run.started_at&.iso8601,
        last_heartbeat_at: run.last_heartbeat_at&.iso8601,
        created_at: run.created_at&.iso8601
      }
    end

    def workflow_evidence(workflow)
      evidence = {
        workflow_id: workflow.id,
        workflow_state: workflow.state,
        trigger_kind: workflow.trigger_kind,
        job_id: workflow.job_id,
        job_state: workflow.job.state,
        created_at: workflow.created_at&.iso8601,
        started_at: workflow.started_at&.iso8601,
        worker_hostname: workflow.worker_hostname,
        worker_storage_key: workflow.worker_storage_key
      }
      unit = workflow.work_unit
      return evidence unless unit

      evidence.merge(
        work_intent_id: unit.work_intent_id,
        work_intent_kind: unit.work_intent&.kind,
        work_intent_state: unit.work_intent&.state,
        work_unit_id: unit.id,
        work_unit_kind: unit.kind,
        work_unit_state: unit.state,
        work_unit_blocked_reason: unit.blocked_reason,
        work_unit_blocked_until: unit.blocked_until&.iso8601,
        work_unit_blocked_details: unit.blocked_details.presence,
        work_unit_member_job_ids: unit.work_unit_members.map(&:job_id),
        work_unit_active_lock_keys: unit.work_unit_locks.select(&:active?).map(&:lock_key),
        parent_work_unit_id: unit.parent_work_unit_id,
        preempted_by_work_unit_id: unit.preempted_by_work_unit_id,
        preemption_reason: unit.preemption_reason
      )
    end

    def repositories
      @repositories ||= jobs.map(&:repository).compact.uniq
    end

    def active_epic_wide_workflow_for_job?(job)
      WorkEngine::RuntimeOwnership.active_epic_wide_workflow_for_job?(job)
    end

    def active_landing_work_for_job?(job)
      WorkEngine::RuntimeOwnership.active_landing_work_for_job?(job)
    end

    def active_landing_work_units_for_job(job)
      return [] unless job

      work_units.select do |unit|
        unit.active? &&
          !externally_blocked?(unit) &&
          WorkDefinitions.landing_work_unit_kinds.include?(unit.kind) &&
          unit.work_unit_members.any? { |member| member.job_id == job.id } &&
          unit.workflow&.landing_workflow? &&
          Workflow::TriggerKind::ACTIVE_STATES.include?(unit.workflow.state)
      end
    end

    # A unit parked on a condition only an operator can clear is not landing
    # this Job -- it is waiting for a worker that does not exist. Counting it
    # as active landing work marks the Job `landing`, and a Job in `landing`
    # is itself a landing-in-progress signal to the bundler, so the starvation
    # survives releasing the landing lock.
    def externally_blocked?(unit)
      unit.blocked? && WorkUnit::EXTERNALLY_CLEARED_BLOCKED_REASONS.include?(unit.blocked_reason.to_s)
    end

    def active_runtime_work_for_job?(job)
      return false unless job

      @active_runtime_work_for_job ||= {}
      return @active_runtime_work_for_job[job.id] if @active_runtime_work_for_job.key?(job.id)

      job.reload if execute_repairs? && WorkUnits::TerminalWorkflowSync.for_job(job)
      @active_runtime_work_for_job[job.id] = job.any_active_run? || WorkUnits::Ownership.active_for_job?(job)
    end

    def recoverable_cancelled_workflow_for_queued_job?(job, workflow, include_active_start_block: false)
      return false unless workflow&.cancelled?
      return false unless recoverable_cancelled_workflow?(workflow)
      return false if cancelled_workflow_reason(workflow) == EpicWorkflowLock::BLOCK_REASON
      return false if deliberate_cancelled_workflow?(workflow)
      return false if active_epic_wide_workflow_for_job?(job)
      return false unless job.dependencies_satisfied_for_execution?
      return false if !include_active_start_block && cancelled_start_block_still_active?(workflow)

      true
    end

    def cancelled_start_block_still_active?(workflow)
      return false unless workflow&.cancelled?

      reason = start_block_reason(workflow)
      return false if reason.blank?

      current_start_block_active?(workflow, reason)
    end

    def cancelled_start_block_check_after(workflow)
      next_check_at = start_block_next_check_at(workflow)
      return next_check_at if next_check_at&.future?

      now + StepDispatcher::START_BLOCKED_BACKOFF
    end

    def cancelled_start_block_workflow_for_intent(intent)
      relaunchability = work_intent_relaunchability(intent)
      job = jobs.find { |candidate| candidate.id == relaunchability.representative_job_id } ||
        Job.find_by(id: relaunchability.representative_job_id)
      latest = latest_workflow_for_job(job)
      latest if cancelled_start_block_still_active?(latest)
    end

    def recoverable_cancelled_workflow?(workflow)
      return false unless workflow

      WorkDefinitions.for(workflow.work_unit&.kind || workflow.trigger_kind).recoverable_cancelled_workflow?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def deliberate_cancelled_workflow?(workflow)
      reason = cancelled_workflow_reason(workflow).to_s
      return true if DELIBERATE_CANCELLED_WORKFLOW_REASONS.include?(reason)
      return true if reason.start_with?("operator_")
      return true if workflow.artifact("retry_cancelled_reason").present?

      false
    end

    def cancelled_workflow_reason(workflow)
      workflow.artifact("start_cancelled_reason").presence || workflow.artifact("cancelled_reason")
    end

    def cancelled_workflow_details(workflow)
      workflow.artifact("start_cancelled_details").presence || workflow.artifact("cancelled_details")
    end

    def seconds_since(timestamp)
      return nil unless timestamp

      (now - timestamp).to_i
    end

    def older_than?(timestamp, duration)
      timestamp.present? && timestamp < now - duration
    end

    def parse_time(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError, TypeError
      nil
    end

    def retry_after_for(run, classification)
      quota_reset = ProviderQuotaReset.retry_after_for_run(run, now: now)
      return quota_reset if provider_reset_aware_classification?(classification) && quota_reset
      return run.user.gh_rate_limit_reset_at if classification.classification == "rate_limited" && run.user.gh_rate_limit_reset_at&.future?

      nil
    end

    def effective_failure_classification(run)
      classification = run.run_failure_classification
      return RunFailureClassifier.persist!(run) if classification.nil?
      return RunFailureClassifier.persist!(run) if stale_server_error_classification?(run, classification)
      return classification unless provider_delayed_classification?(classification)
      return classification if trusted_provider_delay_classification?(run, classification)

      RunFailureClassifier.persist!(run)
    rescue StandardError => e
      Rails.logger.warn("[WorkEngine::Reconciler] failed to refresh Run ##{run.id} failure classification: #{e.class}: #{e.message}")
      classification
    end

    def stale_server_error_classification?(run, classification)
      classification.classification == "application_error" &&
        run.agent_outcome.to_s == "server_error"
    end

    def provider_delayed_classification?(classification)
      classification&.classification.in?([ "rate_limited", ProviderUsageLimit::CLASSIFICATION ])
    end

    def trusted_provider_delay_classification?(run, classification)
      case classification.classification
      when "rate_limited"
        run.user&.gh_rate_limit_reset_at&.future? ||
          ProviderQuotaReset.retry_after_for_run(run, now: now).present?
      when ProviderUsageLimit::CLASSIFICATION
        ProviderQuotaReset.retry_after_for_run(run, now: now).present?
      else
        false
      end
    end

    def provider_reset_aware_classification?(classification)
      classification&.classification.in?([ "rate_limited", ProviderUsageLimit::CLASSIFICATION ])
    end

    def provider_quota_classification?(classification)
      classification&.classification == ProviderUsageLimit::CLASSIFICATION
    end

    def repeated_failure_circuit_open?(run)
      repeated_failure_circuit_for(run).open?
    end

    def repeated_failure_circuit_for(run)
      @repeated_failure_circuits ||= {}
      @repeated_failure_circuits[run.id] ||= WorkEngine::RepeatedFailureCircuit.call(run: run)
    end

    def step_repair_semantics(step)
      return nil unless step

      Step::Kind.fetch(step.kind).repair_semantics.to_s
    rescue ArgumentError
      nil
    end

    def recoverable_branch_divergence?(run)
      return false unless branch_diverged_pr_open_run?(run)
      return false if run.workflow&.artifact("branch_divergence_recovery").present?

      divergence = run.workflow&.artifact("branch_divergence")
      divergence_current_pr_head?(run.job, divergence) ||
        retry_from_current_pr_branch_applies?(run.job, run.workflow, divergence, latest: latest_workflow_for_job(run.job))
    end

    # The genuinely ambiguous branch divergence (BranchTruth) is repaired by
    # retrying from the *current* PR branch, whatever head it has reached.
    # Requiring it to still equal the head recorded at failure skipped the
    # repair whenever the branch moved again -- a second stack rebase -- and
    # left the Job failed for a human. Only the latest failed workflow with no
    # runtime work in flight qualifies, and the PR head must be known.
    def retry_from_current_pr_branch_applies?(job, workflow, divergence, latest:)
      return false unless job&.pr_number.present? && divergence.is_a?(Hash)
      return false if current_pr_head_sha(job).blank?

      workflow == latest && job.failed? && !active_runtime_work_for_job?(job)
    end

    def branch_divergence_recovered_by_current_pr_branch?(workflow)
      workflow&.artifact("branch_divergence_recovery").is_a?(Hash) &&
        workflow.artifact("branch_divergence_recovery")["action"] == "superseded_by_current_pr_branch"
    end

    def branch_diverged_pr_open_run?(run)
      review_publication_step?(run.workflow, run.step&.kind) &&
        run.run_failure_classification&.classification == "branch_diverged"
    end

    def review_publication_step?(workflow, step_kind)
      return false unless workflow && step_kind

      review_publication_step_kinds_for(workflow).include?(step_kind.to_s)
    end

    def review_publication_step_kinds_for(workflow)
      work_definition_for(workflow)&.review_publication_step_kinds || []
    end

    def work_definition_for(workflow)
      WorkDefinitions.for(workflow.trigger_kind)
    rescue WorkDefinitions::UnknownKind
      nil
    end

    def latest_workflow_run?(run)
      workflow = run.workflow
      job = run.job
      workflow && job && workflow == latest_workflow_for_job(job)
    end

    def retry_already_performed_for_run?(run)
      AutoRetryAttempt.unskipped.where(run_id: run.id).where.not(performed_at: nil).exists?
    end

    def repair_failure_still_needs_validation?(run)
      workflow = run.workflow
      return false unless workflow

      failed_repair_workflow_still_needs_validation?(workflow)
    end

    def failed_repair_workflow_still_needs_validation?(workflow)
      return false unless workflow&.failed?
      return false unless workflow.job&.open?
      return false unless Workflows::ValidationSupersession.active_repair_workflow?(workflow)
      return false if latest_workflow_for_job(workflow.job) == workflow
      # A newer whole-Job attempt replaced it: that attempt's own failures are
      # the live ones. Without this an older retry's failure was planned again
      # as soon as the newer attempt finished the Job, and the retry
      # re-implemented an implemented Job.
      return false if Workflows::AutoRetrySupersession.superseded_by_later_job_attempt?(workflow)

      !Workflows::ValidationSupersession.successful_validation_workflow_after?(workflow)
    end

    def failed_run_still_controls_step?(run)
      step = run.step
      return false unless step&.failed?

      controlling_run_for_failed_step(step) == run
    end

    # A retry can be enqueued just before its Workflow crosses a terminal
    # threshold. Terminal descendant cleanup then cancels that newer Run even
    # though it never got a chance to execute. That administrative cancellation
    # must not hide the preceding failure which still explains the failed Step.
    #
    # Only the exact reconciler repair audit marker is ignored here. Operator,
    # supersession, and ordinary cancellation remain authoritative.
    def controlling_run_for_failed_step(step)
      ordered_runs = Run.where(step_id: step.id).order(created_at: :desc, id: :desc).to_a
      latest = ordered_runs.first
      return latest unless terminal_cleanup_non_authoritative_run?(latest)

      preceding = ordered_runs.second
      preceding&.failed? ? preceding : latest
    end

    def terminal_cleanup_non_authoritative_run?(run)
      terminal_cleanup_cancelled_run?(run) || pending_terminal_cleanup_run?(run)
    end

    # Issue classification happens before repair execution. A queued/running
    # replacement under a failed Workflow is guaranteed to be cancelled by the
    # terminal-descendant cleanup plan later in this same reconciliation pass,
    # so it must not temporarily suppress classification of the preceding
    # failure. Cancelled/operator-superseded Workflows are deliberately excluded.
    def pending_terminal_cleanup_run?(run)
      run&.state.in?(Run::ACTIVE_STATES) && run.workflow&.failed?
    end

    def terminal_cleanup_cancelled_run?(run)
      return false unless run&.cancelled?
      return false unless run.workflow&.failed?

      cancellation_transitions = StateTransition.for_subject(run)
        .where(to_state: "cancelled", source: "reconciler")
        .recent
      return true if cancellation_transitions.any? do |transition|
          metadata = transition.metadata.to_h
          metadata["repair_action"] == "cancel_terminal_workflow_active_descendants" &&
            metadata["reason_key"] == "cancel_terminal_workflow_active_descendants"
        end

      # Older replacement Runs can be inserted directly as cancelled by the
      # terminal-workflow guard, before AASM has a transition to audit. They
      # are safe to ignore only when they never started, produced no outcome,
      # and have no transition at all. A deliberate cancellation goes through
      # a recorded operator/system transition and remains authoritative.
      run.started_at.nil? &&
        run.agent_outcome.blank? &&
        StateTransition.for_subject(run).none?
    end

    def retry_until_failure_superseded_by_later_success?(step)
      return false unless step&.failed?
      return false if step.loop_id.blank?

      steps_for_workflow(step.workflow).any? do |candidate|
        candidate.loop_id == step.loop_id &&
          candidate.position.to_i > step.position.to_i &&
          retry_until_barrier_step_for_reconciliation?(candidate) &&
          candidate.succeeded?
      end
    end

    def retry_until_barrier_step_for_reconciliation?(step)
      step.loop_id.present? && Step::Kind.fetch(step.kind).fail_policy == :loop_iteration
    rescue ArgumentError
      false
    end

    def divergence_current_pr_head?(job, divergence)
      return false unless job&.pr_number.present?
      return false unless divergence.is_a?(Hash)

      remote_sha = divergence["remote_sha"].presence
      remote_sha.present? && current_pr_head_sha(job).present? && remote_sha == current_pr_head_sha(job)
    end

    def current_pr_head_sha(job)
      return nil unless job
      return job[:head_sha].presence if job.has_attribute?(:head_sha)

      job.mergeability_head_sha.presence || job.pr_checks_sha.presence
    end

    def job_label(job)
      job.slug
    end

    def context_description
      parts = []
      parts << "job=#{job_id}" if job_id.present?
      parts << "workflow=#{workflow_id}" if workflow_id.present?
      parts << "run=#{run_id}" if run_id.present?
      return "" if parts.empty?

      " (#{parts.join(', ')})"
    end
  end
end
