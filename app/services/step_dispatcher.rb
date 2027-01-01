class StepDispatcher
  LOOP_EXHAUSTED_AFTER_GRADER_FAILURE = "loop_exhausted_after_grader_failure".freeze
  PROVIDER_ROUTING_HOLD_REASON = "provider_routing_hold".freeze
  CODING_MODE_HOLD_REASON = "coding_mode_hold".freeze
  # When a Step transitions to `succeeded`, find the next runnable
  # step in its workflow's chain and create a Run on it. If there
  # is no next runnable step (chain end OR all downstream steps
  # cancelled), transition the Workflow itself to succeeded.
  #
  # Wired up via Step#after_update_commit when state → succeeded.
  def self.advance_from(step, check_phase_admission: true)
    new(step.workflow, advancing_from: step, check_phase_admission: check_phase_admission).advance!
  end

  def self.finish_workflow!(workflow)
    new(workflow).send(:finish_workflow!)
  end

  # Kick off a freshly-instantiated Workflow. Caller (Job#after_
  # create_commit for issue Jobs, polling jobs for follow-up
  # workflows) instantiates Workflows::* in a transaction; once
  # the transaction commits, calls this to create the first Run
  # and let SQ pick it up.
  #
  # Idempotent — if the workflow's first step already has a Run,
  # this is a no-op.
  def self.start_workflow(workflow, parent_session_id: nil, prompt: nil)
    first = startable_first_step(workflow)
    return unless first

    if start_hold_reason(workflow) == PROVIDER_ROUTING_HOLD_REASON
      Rails.logger.info(
        "[StepDispatcher] workflow #{workflow.id} (#{workflow.trigger_kind}) held by provider routing rule"
      )
      return
    end

    if workflow.job.closed? && !redeploy_on_closed_job?(workflow)
      cancel_unstartable_closed_job_workflow!(workflow)
      return
    end

    if workflow.job.backlog? && !workflow.job.releasing_from_backlog
      record_start_blocked!(workflow, BACKLOG_BLOCK_REASON, backoff: START_BLOCKED_BACKOFF) unless start_blocked_backoff_active?(workflow, BACKLOG_BLOCK_REASON)
      warn_if_stuck_queued(workflow, BACKLOG_BLOCK_REASON)
      return
    end

    if (probe = RepositoryExecutionProbeGate.blocking_probe_for(workflow))
      details = { "probe_id" => probe.id, "summary" => probe.result.to_h["summary"] }
      record_start_blocked!(workflow, REPOSITORY_PREFLIGHT_BLOCK_REASON, backoff: START_BLOCKED_BACKOFF, details: details)
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
      warn_if_stuck_queued(workflow, REPOSITORY_PREFLIGHT_BLOCK_REASON)
      return
    end
    clear_start_blocked!(workflow, REPOSITORY_PREFLIGHT_BLOCK_REASON)

    if start_hold_reason(workflow) == CODING_MODE_HOLD_REASON
      Rails.logger.info(
        "[StepDispatcher] workflow #{workflow.id} (#{workflow.trigger_kind}) held: " \
        "job #{workflow.job_id} in coding state (linked_chat_id=#{workflow.job.linked_chat_id})"
      )
      return
    end

    if (blocking_workflow = EpicWorkflowLock.blocking_workflow_for(workflow))
      if workflow.epic_wide?
        cancel_unstartable_epic_workflow_conflict!(workflow, blocking_workflow)
      else
        record_start_blocked!(
          workflow,
          EPIC_WIDE_BLOCK_REASON,
          backoff: START_BLOCKED_BACKOFF,
          details: {
            "blocking_workflow_id" => blocking_workflow.id,
            "blocking_workflow_slug" => blocking_workflow.slug,
            "blocking_trigger_kind" => blocking_workflow.trigger_kind
          }
        )
        WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
        warn_if_stuck_queued(workflow, "#{EPIC_WIDE_BLOCK_REASON}: #{blocking_workflow.slug}")
      end
      return
    end
    clear_start_blocked!(workflow, EPIC_WIDE_BLOCK_REASON)

    if (member = EpicWorkflowLock.running_member_workflow_for(workflow))
      record_start_blocked!(
        workflow,
        EPIC_MEMBER_WORK_BLOCK_REASON,
        backoff: START_BLOCKED_BACKOFF,
        details: {
          "blocking_workflow_id" => member.id,
          "blocking_workflow_slug" => member.slug,
          "blocking_trigger_kind" => member.trigger_kind
        }
      )
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
      warn_if_stuck_queued(workflow, "#{EPIC_MEMBER_WORK_BLOCK_REASON}: #{member.slug}")
      return
    end
    clear_start_blocked!(workflow, EPIC_MEMBER_WORK_BLOCK_REASON)

    if epic_sibling_blocking?(workflow)
      reason = EPIC_SIBLING_BLOCK_REASON
      return if start_blocked_backoff_active?(workflow, reason)

      record_start_blocked!(workflow, reason, backoff: START_BLOCKED_BACKOFF)
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
      warn_if_stuck_queued(workflow, reason)
      return
    end
    clear_start_blocked!(workflow, EPIC_SIBLING_BLOCK_REASON)

    if manually_paused?(workflow)
      record_manual_pause!(workflow)
      warn_if_stuck_queued(workflow, MANUAL_PAUSE_REASON)
      return
    end
    clear_start_blocked!(workflow, MANUAL_PAUSE_REASON)

    if landing_queue_paused?(workflow)
      record_landing_queue_pause!(workflow)
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
      warn_if_stuck_queued(workflow, LANDING_PAUSE_BLOCK_REASON)
      return
    end
    clear_start_blocked!(workflow, LANDING_PAUSE_BLOCK_REASON)

    if workflow.job.dependencies_failed_for_execution?
      return park_landing_start!(workflow, DEPENDENCY_FAILED_BLOCK_REASON, details: failed_dependency_details(workflow.job)) if workflow.landing_workflow?

      cancel_unstartable_rebase_workflow!(workflow, DEPENDENCY_FAILED_BLOCK_REASON)
      unless RebaseWorkflowSelector::TRIGGER_KINDS.include?(workflow.trigger_kind)
        record_start_blocked!(workflow, DEPENDENCY_FAILED_BLOCK_REASON, backoff: START_BLOCKED_BACKOFF, details: failed_dependency_details(workflow.job)) unless start_blocked_backoff_active?(workflow, DEPENDENCY_FAILED_BLOCK_REASON)
      end
      warn_if_stuck_queued(workflow, DEPENDENCY_FAILED_BLOCK_REASON)
      return
    end
    clear_start_blocked!(workflow, DEPENDENCY_FAILED_BLOCK_REASON)

    unless merge_train_workflow?(workflow)
      stack_resolution = JobStackResolver.new(workflow.job, workflow: workflow).resolve!
      unless stack_resolution.ready?
        reason = stack_resolution.reason || STACK_BLOCK_REASON
        return park_landing_start!(workflow, reason, details: stack_resolution.blocker) if workflow.landing_workflow?

        cancel_unstartable_rebase_workflow!(workflow, reason)
        unless RebaseWorkflowSelector::TRIGGER_KINDS.include?(workflow.trigger_kind)
          record_start_blocked!(workflow, reason, backoff: START_BLOCKED_BACKOFF, details: stack_resolution.blocker) unless start_blocked_backoff_active?(workflow, reason)
        end
        warn_if_stuck_queued(workflow, reason)
        return
      end
      record_stack_resolution_artifacts!(workflow, stack_resolution)
    end
    clear_start_blocked!(workflow, STACK_BLOCK_REASON)
    clear_start_blocked!(workflow, FAN_IN_BLOCK_REASON)
    clear_start_blocked!(workflow, WITHDRAWN_APPROVAL_BLOCK_REASON)

    unless workflow.job.ready_for_execution?
      if workflow.landing_workflow?
        details = { "waiting_for_epic_release" => workflow.job.blocked_by_epic_before_execution? }
        return park_landing_start!(workflow, JOB_BLOCK_REASON, details: details)
      end

      cancel_unstartable_rebase_workflow!(workflow, JOB_BLOCK_REASON)
      unless RebaseWorkflowSelector::TRIGGER_KINDS.include?(workflow.trigger_kind)
        record_start_blocked!(workflow, JOB_BLOCK_REASON, backoff: START_BLOCKED_BACKOFF) unless start_blocked_backoff_active?(workflow, JOB_BLOCK_REASON)
      end
      warn_if_stuck_queued(workflow, JOB_BLOCK_REASON)
      return
    end
    clear_start_blocked!(workflow, JOB_BLOCK_REASON)

    if (veto = work_gate_veto(workflow))
      reason = veto.reason
      return if start_blocked_backoff_active?(workflow, reason)

      record_start_blocked!(workflow, reason, backoff: START_BLOCKED_BACKOFF,
        details: veto.details.merge("message" => veto.message, "landing" => veto.landing?, "work_gate" => true))
      # Like the Epic-wide and landing-pause gates above. Without it this gate
      # had nothing scheduled to look again, so a workflow blocked here waited
      # on a main-health transition rather than on its own backoff.
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
      warn_if_stuck_queued(workflow, reason)
      return
    end
    previous_work_gate_reason = workflow.artifact("start_blocked_details").to_h["work_gate"] && workflow.artifact("start_blocked_reason")
    clear_start_blocked!(workflow, previous_work_gate_reason || MAIN_HEALTH_BLOCK_REASON)

    if urgent_blocking?(workflow)
      reason = URGENT_BLOCK_REASON
      return if start_blocked_backoff_active?(workflow, reason)

      record_start_blocked!(workflow, reason, backoff: START_BLOCKED_BACKOFF)
      # The gate also releases when the urgent Job stops progressing
      # (UrgentWorkGate), which wakes nothing; only closing one does
      # (UrgentJobClosedJob). Look again on our own backoff, as the
      # main-health gate above does.
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
      warn_if_stuck_queued(workflow, reason)
      return
    end
    clear_start_blocked!(workflow, URGENT_BLOCK_REASON)

    refresh_default_workflow_agent_provider!(workflow)
    run_provider_candidate = run_provider_candidate_for(first, workflow)
    return if run_provider_candidate.nil?

    provider_pause = if routed_failover_already_admitted?(workflow, run_provider_candidate)
      ProviderAvailabilityPause::Decision.new(
        pause: false,
        reason: nil,
        provider: run_provider_candidate.provider,
        threshold_percent: nil,
        remaining_percent: nil,
        retry_at: nil,
        availability: nil,
        failover: nil
      )
    else
      ProviderAvailabilityPause.call(
        workflow: workflow,
        task_key: provider_task_key_for(first, workflow),
        candidate: run_provider_candidate
      )
    end
    apply_provider_failover!(workflow, provider_pause) if provider_pause.failover? && !step_specific_provider_task_key?(first, workflow)
    if provider_pause.pause?
      backoff = provider_pause.retry_at ? provider_pause.retry_at - Time.current : START_BLOCKED_BACKOFF
      record_pause!(
        workflow,
        PROVIDER_AVAILABILITY_BLOCK_REASON,
        backoff: [ backoff, START_BLOCKED_BACKOFF.to_i ].max.seconds,
        details: provider_pause.details
      )
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait_until: provider_pause.retry_at, priority: workflow.solid_queue_priority)
      schedule_landing_queue_recheck!(workflow, [ provider_pause.retry_at - Time.current, START_BLOCKED_BACKOFF.to_i ].max.seconds) if workflow.landing_workflow?
      warn_if_stuck_queued(workflow, "#{PROVIDER_AVAILABILITY_BLOCK_REASON}: #{provider_pause.reason}")
      return
    end
    clear_start_blocked!(workflow, PROVIDER_AVAILABILITY_BLOCK_REASON)

    if capability_worker_deferred?(first, workflow, backoff: START_BLOCKED_BACKOFF)
      warn_if_stuck_queued(workflow, RunQueueResolver::BLOCKED_OUTCOME)
      return
    end
    clear_start_blocked!(workflow, RunQueueResolver::BLOCKED_OUTCOME)

    admission = WorkflowAdmissionBudget.call(workflow: workflow)
    unless admission.admit?
      reason = ADMISSION_BLOCK_REASON
      backoff = admission.delay_until ? admission_backoff(admission) : START_BLOCKED_BACKOFF

      if workflow.landing_workflow?
        details = admission.artifact
        block_landing_for_admission!(
          workflow,
          backoff: backoff,
          details: details,
          extra_artifacts: {
            "workflow_admission_decision" => details,
            "workflow_admission_decided_at" => Time.current.iso8601
          }
        )
        warn_if_stuck_queued(workflow, "#{reason}: #{admission.reason}")
        return
      end

      return if start_blocked_backoff_active?(workflow, reason)

      record_start_blocked!(
        workflow,
        reason,
        backoff: backoff,
        details: admission.artifact
      )
      WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: backoff, priority: workflow.solid_queue_priority)
      warn_if_stuck_queued(workflow, "#{reason}: #{admission.reason}")
      return
    end
    record_admission_decision!(workflow, admission)
    clear_start_blocked!(workflow, ADMISSION_BLOCK_REASON)

    run = create_run_and_enqueue(first, workflow,
                                 parent_session_id: parent_session_id,
                                 prompt: prompt,
                                 check_phase_admission: false)
    workflow.job.log_pending_dependency_warnings!
    log_prepare_skip(run, workflow)
    run
  end

  def self.routed_failover_already_admitted?(workflow, candidate)
    decision = workflow.artifact("provider_failover_decision").to_h
    decision["selected_provider"] == candidate.provider && decision["exhausted"] != true
  end

  # An active routing hold on this Step, or on the whole Workflow (a hold
  # recorded without a Step).
  def self.provider_routing_holding_step?(step)
    step.workflow.provider_routing_holds.active.where(step_id: [ step.id, nil ]).exists?
  end

  # The first Step when the Workflow has not started yet, else nil. Callers
  # that do expensive work before start_workflow (WorkUnits::Launcher routes
  # the provider and evaluates WorkUnit gates) ask this first, so a start that
  # would return here does not pay for that work.
  def self.startable_first_step(workflow)
    first = workflow.first_step
    return unless first
    return unless first.runs.none? || first.awaiting_run?

    first
  end

  # Whether start_workflow would stop at the Epic sibling gate without doing
  # anything: a linear Epic's later child waits for its sibling's turn, and
  # that block is already recorded with its recheck scheduled. Asked by the
  # same callers as startable_first_step, before their provider routing.
  def self.sibling_turn_wait_recorded?(workflow)
    start_blocked_backoff_active?(workflow, EPIC_SIBLING_BLOCK_REASON) && epic_sibling_blocking?(workflow)
  end

  def self.provider_routing_held?(workflow)
    workflow.provider_routing_holds.active.exists?
  end

  # The holds start_workflow honours without recording a start block: each is
  # released by its own owner (the routing hold's release, Coding Mode handing
  # the implement step back), not by a retried start. The reconciler asks the
  # same question, so it waits instead of planning a start that is refused
  # every pass (F176).
  def self.start_hold_reason(workflow)
    return PROVIDER_ROUTING_HOLD_REASON if provider_routing_held?(workflow)
    return CODING_MODE_HOLD_REASON if Feature.coding_mode_enabled? && workflow.job&.coding?

    nil
  end

  # Rebase and stack-rebase workflows must proceed even when main is broken —
  # they may be part of the recovery path. main_grader IS the health-check
  # workflow, so it must never be blocked by the state it is trying to measure.
  # The fix-main direct job must also be exempt: it IS the recovery agent.
  MAIN_HEALTH_EXEMPT_TRIGGERS = %w[ rebase stack_rebase main_grader ].freeze
  URGENT_EXEMPT_TRIGGERS = %w[ main_grader ].freeze
  URGENT_BLOCKING_STATES = %w[ needs_triage triaging blocked_by_epic queued running implemented approved landing coding ].freeze
  BACKLOG_BLOCK_REASON = "job_backlogged"
  MAIN_HEALTH_BLOCK_REASON = "main_branch_broken"
  URGENT_BLOCK_REASON = "urgent_job_active"
  # Retries allowed for a step whose run died of infrastructure, before the
  # workflow is allowed to hard-fail. Bounded so a genuinely unrunnable step
  # cannot spin: a third failure is no longer plausibly a passing worker.
  INFRASTRUCTURE_STEP_RETRY_LIMIT = 2
  # Step detail marking a plain Step a Try branch inserted (see #try_node_for).
  BRANCH_PLAIN_STEP = "try_branch_plain_step".freeze
  DEPENDENCY_FAILED_BLOCK_REASON = "dependency_failed"
  WITHDRAWN_APPROVAL_BLOCK_REASON = Job::WITHDRAWN_APPROVAL_DEPENDENCY_BLOCK_REASON
  STACK_BLOCK_REASON = "stack_dependencies_not_ready"
  FAN_IN_BLOCK_REASON = JobStackResolver::FAN_IN_BLOCK_REASON
  JOB_BLOCK_REASON = "job_not_ready_for_execution"
  ADMISSION_BLOCK_REASON = "workflow_admission_budget"
  PROVIDER_AVAILABILITY_BLOCK_REASON = "provider_availability"
  EPIC_WIDE_BLOCK_REASON = EpicWorkflowLock::BLOCK_REASON
  EPIC_MEMBER_WORK_BLOCK_REASON = "epic_member_work_running"
  EPIC_SIBLING_BLOCK_REASON = "epic_sibling_implementation_active"
  PAUSE_REASON_ADMISSION = ADMISSION_BLOCK_REASON
  PAUSE_REASON_RESOURCE_SAFETY = "resource_safety"
  MANUAL_PAUSE_REASON = "manual_pause"
  LANDING_PAUSE_BLOCK_REASON = "landing_paused"
  REPOSITORY_PREFLIGHT_BLOCK_REASON = "repository_preflight_required_command_unavailable"
  PHASE_ADMISSION_RECHECK_DELAY = 10.minutes
  START_BLOCKED_BACKOFF = 5.minutes

  def self.manually_paused?(workflow)
    if workflow.work_unit
      return workflow.work_unit.pause_requested? || workflow.job.manual_paused?
    end

    workflow.job.manual_paused?
  end

  def self.landing_queue_paused?(workflow)
    return false unless workflow.landing_workflow?

    job = workflow.job
    job.user.landing_paused? || job.owner_user&.landing_paused?
  end

  def self.main_health_blocking?(workflow)
    WorkGates.evaluate(workflow:).veto_for(MAIN_HEALTH_BLOCK_REASON).present?
  end

  def self.work_gate_veto(workflow) = WorkGates.evaluate(workflow:).first

  def self.merge_train_workflow?(workflow)
    workflow.trigger_kind == "merge_train" && workflow.artifact("merge_train_id").present?
  end

  def self.urgent_blocking?(workflow)
    return false if URGENT_EXEMPT_TRIGGERS.include?(workflow.trigger_kind)
    return false if workflow.job.priority == "urgent"

    repository = Repository.find(workflow.job.repository_id)
    blocking_jobs = repository.jobs
      .where(priority: "urgent")
      .where(state: URGENT_BLOCKING_STATES)

    unless repository.main_branch_repair_blocks_work?
      blocking_jobs = blocking_jobs
        .where(system_kind: nil)
        .or(blocking_jobs.where.not(system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR))
    end

    # Only urgent Jobs that are actually moving may hold this gate; a parked
    # one would otherwise starve every non-urgent Job in the repository for as
    # long as it sat there.
    UrgentWorkGate.progressing(blocking_jobs.to_a).any?
  end

  # A linear Epic's implementation turn. Read from one snapshot: reading
  # "running" and "queued" in separate queries let a sibling whose RunJob
  # started in between fall out of both answers, and both children
  # implemented at once (formal/SyrusModel/EpicTurn.lean, two_query_race).
  def self.epic_sibling_blocking?(workflow)
    active = epic_implementation_workflows(workflow)
    return false unless active

    return true if active.any? { |candidate| candidate.running? && candidate.job_id != workflow.job_id }
    return false if active.any? { |candidate| candidate.running? && candidate.job_id == workflow.job_id }

    queued = active.select(&:queued?).sort_by { |candidate| [ candidate.created_at, candidate.id ] }
    winner = epic_sibling_turn_winner(queued)

    winner.present? && winner.job_id != workflow.job_id
  end

  # A sibling implementation Workflow already running in this Workflow's
  # linear Epic, if any. Paths that restart implementation without going
  # through start_workflow (step retries) must not run alongside it.
  def self.epic_sibling_implementation_running(workflow)
    epic_implementation_workflows(workflow)&.find { |candidate| candidate.running? && candidate.job_id != workflow.job_id }
  end

  def self.epic_implementation_workflows(workflow)
    epic = workflow.job.epic
    return nil unless epic&.resolved_epic_dependency_policy == "linear"
    return nil unless WorkIntents::Fulfillment::IMPLEMENTATION_TRIGGER_KINDS.include?(workflow.trigger_kind)

    Workflow
      .where(job_id: epic.jobs.select(:id))
      .where(trigger_kind: WorkIntents::Fulfillment::IMPLEMENTATION_TRIGGER_KINDS)
      .where(state: %w[queued running])
      .select(:id, :job_id, :state, :created_at)
      .to_a
  end

  # The oldest queued implementation workflow takes the Epic's turn -- unless
  # its Job still waits on a sibling that is itself queued. That sibling cannot
  # start while the turn is taken, and the waiting Job cannot start until the
  # sibling has a branch to stack on, so the turn passes to the next candidate.
  # A retried stack parent is queued after its child's initial workflow, which
  # is how that order arises.
  def self.epic_sibling_turn_winner(queued)
    return queued.first if queued.size < 2

    queued_job_ids = queued.map(&:job_id).to_set
    waiting_job_ids = JobDependency
      .where(job_id: queued_job_ids.to_a, depends_on_job_id: queued_job_ids.to_a)
      .where.not("job_dependencies.job_id = job_dependencies.depends_on_job_id")
      # Both ends: the same-Epic approval check reads the dependent Job too.
      .includes(:job, :depends_on_job)
      .reject(&:execution_dependency_satisfied?)
      .map(&:job_id)
      .to_set

    queued.find { |candidate| !waiting_job_ids.include?(candidate.job_id) } || queued.first
  end

  def self.start_blocked_backoff_active?(workflow, reason)
    return false unless WorkUnits::StartBlock.for(workflow).blocked_for?(reason)

    next_check_at = WorkUnits::StartBlock.for(workflow).next_check_at
    next_check_at.present? && next_check_at.future?
  end

  def self.failed_dependency_details(job)
    dependencies = job.failed_dependencies_for_execution
    return nil if dependencies.empty?

    {
      "dependencies" => dependencies.map do |dependency|
        target = dependency.depends_on_job
        {
          "dependency_id" => dependency.id,
          "job_id" => target&.id,
          "slug" => target&.slug,
          "state" => target&.state,
          "satisfaction_mode" => dependency.satisfaction_mode,
          "required_deployment_stage_name" => dependency.required_deployment_stage_name,
          "latest_deployment_stage" => App::DependencyGatePayload.for(dependency)[:latest_deployment_stage]
        }.compact
      end
    }
  end

  def self.record_start_blocked!(workflow, reason, backoff:, details: nil)
    now = Time.current
    current = workflow.artifacts || {}
    same_reason = current["start_blocked_reason"] == reason
    blocked_since = same_reason ? current["start_blocked_at"] : nil
    current_count = same_reason ? current["start_blocked_count"].to_i : 0
    artifacts = current.merge(
        "start_blocked_reason" => reason,
        "start_blocked_at" => blocked_since.presence || now.iso8601,
        "start_blocked_last_seen_at" => now.iso8601,
        "start_blocked_next_check_at" => (now + backoff).iso8601,
        "start_blocked_count" => current_count + 1
      )
    if details.present?
      artifacts["start_blocked_details"] = details
    else
      artifacts.delete("start_blocked_details")
    end
    workflow.update!(artifacts: artifacts)
    record_work_unit_blocked!(workflow, reason, blocked_until: now + backoff, details: details)
  end

  def self.record_admission_decision!(workflow, decision)
    artifacts = workflow.artifacts.to_h.merge(
      "workflow_admission_decision" => decision.artifact,
      "workflow_admission_decided_at" => Time.current.iso8601
    )
    artifacts["workflow_admission_override"] = decision.artifact if decision.override
    workflow.update!(artifacts: artifacts)
  end

  def self.admission_backoff(admission)
    [ admission.delay_until - Time.current, START_BLOCKED_BACKOFF.to_i ].max.seconds
  end

  def self.record_stack_resolution_artifacts!(workflow, resolution)
    return if resolution.artifacts.blank?

    artifacts = workflow.artifacts.to_h.merge(resolution.artifacts)
    prepared = resolution.artifacts["prepared_stack_base"]
    if prepared.is_a?(Hash) && prepared["branch_name"].present?
      artifacts[RebaseTarget::BASE_BRANCH_ARTIFACT] = prepared["branch_name"]
      artifacts[RebaseTarget::BASE_SHA_ARTIFACT] = prepared["head_sha"] if prepared["head_sha"].present?
    end
    workflow.update!(artifacts: artifacts)
  end

  # Mirrors WorkflowWorkspace#commit_sha_revision? — a deploy Workflow on an
  # already-landed, closed Job is a legitimate redeploy (checks out
  # landed_sha instead of the deleted PR branch), not a stray workflow left
  # over on a Job that's done. Every other trigger_kind still can't start
  # once its Job is closed.
  def self.redeploy_on_closed_job?(workflow)
    workflow.trigger_kind == "deploy" && workflow.job.landed_sha.present?
  end

  # Reads the Job row fresh: a closer in another process must be seen.
  def self.job_closed_for_execution?(workflow)
    return false unless workflow.job_id
    return false unless Job.where(id: workflow.job_id, state: "closed").exists?

    !redeploy_on_closed_job?(workflow)
  end

  def self.cancel_unstartable_closed_job_workflow!(workflow)
    WorkUnits::WorkflowCancellation.cancel!(
      workflow,
      reason: "job_closed",
      cause: { kind: "dependency_invalidation", initiator_class: "system",
               control_path: "step_dispatcher#cancel_unstartable_closed_job_workflow!",
               source: { "job_id" => workflow.job_id } },
      artifacts: {
        "start_cancelled_reason" => "job_closed",
        "start_cancelled_at" => Time.current.iso8601
      }
    )
    Rails.logger.info("[StepDispatcher] workflow #{workflow.id} (#{workflow.trigger_kind}) cancelled: job #{workflow.job_id} is closed")
  end

  def self.clear_start_blocked!(workflow, reason)
    return unless WorkUnits::WorkflowBlockProjection.blocked_for?(workflow, start_blocked_reason: reason) ||
      start_block_artifacts_match?(workflow, reason)

    cleared = (workflow.artifacts || {}).except(
      "start_blocked_reason",
      "start_blocked_at",
      "start_blocked_last_seen_at",
      "start_blocked_next_check_at",
      "start_blocked_count",
      "start_blocked_details",
      "pause_reason",
      "pause_kind",
      "pause_started_at",
      "pause_last_seen_at",
      "pause_next_check_at",
      "pause_details"
    )
    workflow.update!(artifacts: cleared)
    clear_work_unit_blocked!(workflow, reason)
  end

  def self.start_block_artifacts_match?(workflow, reason)
    workflow.artifact("start_blocked_reason") == reason ||
      workflow.artifact("pause_reason") == reason
  end

  def self.record_work_unit_blocked!(workflow, reason, blocked_until:, details: nil)
    WorkUnits::WorkflowBlockProjection.record!(
      workflow,
      start_blocked_reason: reason,
      blocked_until: blocked_until,
      details: details
    )
  end

  def self.clear_work_unit_blocked!(workflow, reason)
    WorkUnits::WorkflowBlockProjection.clear!(workflow, start_blocked_reason: reason)
  end

  def self.parse_artifact_time(value)
    Time.iso8601(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def self.cancel_unstartable_rebase_workflow!(workflow, reason)
    return unless RebaseWorkflowSelector::TRIGGER_KINDS.include?(workflow.trigger_kind)

    WorkUnits::WorkflowCancellation.cancel!(
      workflow,
      reason: reason,
      cause: { kind: "stack_topology_repair", initiator_class: "system",
               control_path: "step_dispatcher#cancel_unstartable_rebase_workflow!",
               source: { "job_id" => workflow.job_id } },
      artifacts: {
        "start_blocked_reason" => reason,
        "start_blocked_at" => Time.current.iso8601
      }
    )
    nil
  end

  def self.cancel_unstartable_epic_workflow_conflict!(workflow, blocking_workflow)
    WorkUnits::WorkflowCancellation.cancel!(
      workflow,
      reason: EPIC_WIDE_BLOCK_REASON,
      cause: { kind: "supersession", initiator_class: "Workflow", initiator_id: blocking_workflow.id,
               control_path: "step_dispatcher#cancel_unstartable_epic_workflow_conflict!",
               source: { "blocking_workflow_id" => blocking_workflow.id } },
      by_work_unit: blocking_workflow.work_unit,
      artifacts: {
        "start_cancelled_reason" => EPIC_WIDE_BLOCK_REASON,
        "start_cancelled_at" => Time.current.iso8601,
        "start_cancelled_details" => {
          "blocking_workflow_id" => blocking_workflow.id,
          "blocking_workflow_slug" => blocking_workflow.slug,
          "blocking_trigger_kind" => blocking_workflow.trigger_kind
        }
      }
    )
    Rails.logger.info(
      "[StepDispatcher] workflow #{workflow.id} (#{workflow.trigger_kind}) cancelled: " \
      "Epic-wide workflow #{blocking_workflow.id} (#{blocking_workflow.trigger_kind}) is already active"
    )
  end

  # A landing already under way (an earlier step ran) that cannot place its next
  # step fails and is held, because parking it in flight would give up the
  # repository slot mid-landing (LandingSlot.cannotPlace). A landing that has
  # not started is parked instead (park_landing_start!).
  def self.fail_in_flight_landing_workflow!(workflow, reason, details: nil, next_check_at: nil, extra_artifacts: {},
                                              failure_code: LandingFailureCode::LANDING_START_BLOCKED)
    artifacts = (workflow.artifacts || {}).merge(
      "failure_reason" => reason,
      Workflows::AutoMerge::LANDING_FAILURE_CODE_ARTIFACT => failure_code,
      "start_blocked_reason" => reason,
      "start_blocked_at" => Time.current.iso8601
    ).merge(extra_artifacts)
    artifacts["start_blocked_details"] = details if details.present?
    artifacts["start_blocked_next_check_at"] = next_check_at.iso8601 if next_check_at.present?
    workflow.artifacts = artifacts
    workflow.failure_reason = reason
    workflow.declare_problem_for_reason(failure_code, evidence: { reason: reason })
    workflow.fail! if workflow.may_fail?
    workflow.save!
    nil
  end

  # A landing that cannot start yet (a dependency failed, its stack is not
  # ready, the Job is not ready, no worker can place it, main is broken) is
  # parked as a WAIT, like the admission path below: it stays queued, its
  # WorkUnit is blocked with the reason, which gives the repository landing slot
  # back (PrestartSlot), and it looks again after the backoff. It is never
  # failed: a start refusal is a condition outside the landing's own work, so
  # it is not an attempt and cannot spend a retry budget (ProbeWait,
  # LandingSlot.held_not_relaunched).
  def self.park_landing_start!(workflow, reason, details: nil, backoff: START_BLOCKED_BACKOFF)
    return nil if start_blocked_backoff_active?(workflow, reason)

    record_start_blocked!(workflow, reason, backoff: backoff, details: details)
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: backoff, priority: workflow.solid_queue_priority)
    schedule_landing_queue_recheck!(workflow, backoff)
    warn_if_stuck_queued(workflow, reason)
    nil
  end

  def self.block_landing_for_admission!(workflow, backoff:, details: nil, extra_artifacts: {})
    now = Time.current
    reason = "landing start blocked: workflow admission budget"
    artifacts = (workflow.artifacts || {}).merge(
      "start_blocked_reason" => reason,
      "start_blocked_at" => workflow.artifact("start_blocked_at").presence || now.iso8601,
      "start_blocked_last_seen_at" => now.iso8601,
      "start_blocked_next_check_at" => (now + backoff).iso8601
    ).merge(extra_artifacts)
    artifacts["start_blocked_details"] = details if details.present?
    workflow.update!(artifacts: artifacts)
    record_work_unit_blocked!(workflow, reason, blocked_until: now + backoff, details: details)
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: backoff, priority: workflow.solid_queue_priority)
    schedule_landing_queue_recheck!(workflow, backoff)
    nil
  end

  def self.schedule_landing_queue_recheck!(workflow, backoff)
    LandingQueueProcessorJob
      .set(wait: backoff, priority: workflow.job.solid_queue_priority)
      .perform_later
  end

  def self.warn_if_stuck_queued(workflow, reason)
    return if RebaseWorkflowSelector::TRIGGER_KINDS.include?(workflow.trigger_kind)
    return unless workflow.queued?

    Rails.logger.warn(
      "[StepDispatcher] workflow #{workflow.id} (#{workflow.trigger_kind}) left queued with 0 runs: " \
      "#{reason} job_id=#{workflow.job_id}"
    )
  end

  # Single point that creates a Run on a Step. Run's
  # after_create_commit auto-enqueues RunJob, so we don't enqueue
  # explicitly. trigger_kind is denormalized from Workflow until
  # commit 9's cleanup migration drops Run.trigger_kind entirely.
  def self.create_run_and_enqueue(step, workflow, parent_session_id: nil, prompt: nil, check_phase_admission: true)
    # Ancestry first, top down (NY40): a deferred start blocks the WorkUnit.
    Workflow.transaction do
      Lineage.lock!(step)
      workflow.reload(lock: true)
      step.reload(lock: true)

      return nil if step.terminal?
      # A locking read: a concurrent creator holding this Step's lock commits
      # its Run while this one waits, and a plain read would answer from the
      # snapshot Lineage's discovery reads fixed before the wait (REPEATABLE
      # READ), creating a second Run for the Step. Runs lock after their Step.
      return nil if step.runs.active.lock.exists?
      return nil unless Workflows::ImmutableReviewHeadBarrier.satisfied_for?(step)

      Workflows::ImmutableReviewHeadBarrier.stamp!(step, workflow)

      if check_phase_admission && landing_queue_pause_deferred?(step, workflow)
        return nil
      end
      clear_start_blocked!(workflow, LANDING_PAUSE_BLOCK_REASON)

      if check_phase_admission && work_unit_runtime_deferred?(step, workflow)
        return nil
      end

      refresh_default_workflow_agent_provider!(workflow)
      run_provider_candidate = run_provider_candidate_for(step, workflow)
      return nil if run_provider_candidate.nil?

      provider_decision = provider_availability_decision(step, workflow, candidate: run_provider_candidate) if check_phase_admission
      return nil if provider_decision&.pause?

      workflow.reload(lock: true)
      run_provider_candidate = run_provider_candidate_for(step, workflow)
      return nil if run_provider_candidate.nil?

      review_failover = ReviewDeclineFailover.selection(step, workflow)
      run_provider_candidate = review_failover&.candidate ||
        routed_step_failover_candidate(step, workflow, run_provider_candidate, decision: provider_decision) ||
        run_provider_candidate

      if check_phase_admission && capability_worker_deferred?(step, workflow, backoff: PHASE_ADMISSION_RECHECK_DELAY)
        return nil
      end

      if check_phase_admission && phase_admission_deferred?(step, workflow)
        return nil
      end

      run_provider_account = if run_provider_candidate.account_id.present?
        workflow.user.provider_accounts.find_by(
          provider_key: run_provider_candidate.provider,
          public_id: run_provider_candidate.account_id
        )
      elsif workflow.agent_provider == run_provider_candidate.provider
        workflow.provider_account
      end

      run = step.runs.create!(
        job: workflow.job,
        trigger_kind: workflow.trigger_kind,
        agent_provider: run_provider_candidate.provider,
        provider_account: run_provider_account,
        model: run_provider_candidate.model,
        effort_level: run_provider_candidate.effort_level,
        iteration: step.iteration,
        parent_session_id: parent_session_id,
        prompt: prompt
      )
      ReviewDeclineFailover.log!(run, step, declined_from: workflow.agent_provider) if review_failover
      run
    end
  end

  def self.work_unit_runtime_deferred?(step, workflow)
    work_unit = workflow.work_unit
    return false unless work_unit&.active?

    result = WorkUnits::Scheduler.evaluate!(work_unit, step: step)
    return false if result.pass?

    if result.reason == WorkUnits::Gates::ManualPause::REASON
      record_manual_pause!(workflow, step: step)
    else
      schedule_blocked_work_unit_recheck!(workflow, result)
    end
    true
  end

  def self.refresh_default_workflow_agent_provider!(workflow)
    return unless workflow.job.job_provider_setting_default?
    selection = workflow.artifact("agent_provider_selection")
    return if selection == "explicit"
    return if selection.blank? && workflow.agent_provider != workflow.job.agent_provider
    return if workflow_has_agentic_run?(workflow)

    current_candidate = ProviderRouting::AvailabilitySelector.candidate(
      provider: workflow.agent_provider.presence || workflow.job.workflow_agent_provider,
      model: workflow.model,
      effort_level: workflow.effort_level
    )
    task_key = workflow.trigger_kind
    routed_selection = ProviderRouting::AvailabilitySelector.call(
      job: LoadedParents.keep(workflow.job) { workflow.job.reload },
      task_key: task_key,
      workflow_trigger_kind: workflow.trigger_kind,
      original_candidate: current_candidate,
      released_hold_rule_ids: workflow.artifact("released_provider_routing_hold_rule_ids"),
      workflow: workflow
    )
    desired_candidate = routed_selection&.candidate ||
      ProviderRouting::AvailabilitySelector.candidate(
        provider: workflow.job.workflow_agent_provider.presence,
        model: workflow.model,
        effort_level: workflow.effort_level
      )
    return if desired_candidate.provider.blank?
    return if desired_candidate.provider == workflow.agent_provider &&
      desired_candidate.model == workflow.model &&
      desired_candidate.effort_level == workflow.effort_level

    artifacts = workflow.artifacts.to_h.merge(
      "agent_provider_selection" => "default",
      "agent_provider_refreshed_at" => Time.current.iso8601,
      "agent_provider_previous" => workflow.agent_provider,
      "agent_provider_resolved" => desired_candidate.provider
    )
    artifacts["agent_provider_routing_decision"] = routed_selection.artifact if routed_selection
    artifacts["provider_failover_decision"] = routed_selection.artifact if routed_selection&.failover?
    workflow.update!(
      agent_provider: desired_candidate.provider,
      model: desired_candidate.model,
      effort_level: desired_candidate.effort_level,
      artifacts: artifacts
    )
  end

  def self.run_provider_candidate_for(step, workflow)
    current_candidate = ProviderRouting::AvailabilitySelector.candidate(
      provider: workflow.agent_provider,
      model: workflow.model,
      effort_level: workflow.effort_level
    )
    if step.details.to_h["panel_member"]
      reviewer_target = reauthorized_reviewer_target(step, step.details["reviewer_target"])
      return ProviderRouting::AvailabilitySelector.candidate(
        provider: step.details["provider"],
        model: step.details["model"],
        effort_level: step.details["effort_level"], reviewer_target: reviewer_target,
        account_id: step.details["account_id"]
      )
    end
    if (panel_execution = step.details.to_h["panel_execution"])
      members = Array(panel_execution["members"])
      if members.one? && members.size >= panel_execution["min_members"].to_i
        member = members.first
        reviewer_target = reauthorized_reviewer_target(step, member["reviewer_target"])
        step.update!(details: step.details.to_h.merge("reviewer_target" => reviewer_target).compact)
        return ProviderRouting::AvailabilitySelector.candidate(
          provider: member["provider"], model: member["model"], effort_level: member["effort_level"], reviewer_target: reviewer_target,
          account_id: member["account_id"]
        )
      end

      return current_candidate
    end
    return current_candidate unless step_specific_provider_task_key?(step, workflow)

    panel = ProviderRouting::AvailabilitySelector.panel(
      job: workflow.job,
      task_key: step.kind,
      trigger: provider_invocation_for(step),
      workflow_trigger_kind: workflow.trigger_kind
    )
    if panel
      if panel.held?
        ProviderRouting::HoldAdmission.apply!(workflow: workflow, decision: panel, step: step)
        return nil
      end
      step.update!(details: step.details.to_h.merge("panel_execution" => panel_execution_payload(panel)))
      member = panel.available_members.first
      if panel.available_members.size > 1 || panel.failed? || member.blank?
        return current_candidate
      end

      return ProviderRouting::AvailabilitySelector.candidate(
        provider: member["provider"], model: member["model"], effort_level: member["effort_level"], reviewer_target: member["reviewer_target"],
        account_id: member["account_id"]
      )
    end

    selection = ProviderRouting::AvailabilitySelector.call(
      job: workflow.job,
      task_key: step.kind,
      trigger: provider_invocation_for(step),
      workflow_trigger_kind: workflow.trigger_kind,
      original_candidate: current_candidate,
      released_hold_rule_ids: workflow.artifact("released_provider_routing_hold_rule_ids"),
      workflow: workflow
    )
    if selection.held?
      workflow.update!(
        artifacts: workflow.artifacts.to_h.merge("agent_provider_routing_decision" => selection.artifact)
      )
      ProviderRouting::HoldAdmission.apply!(workflow: workflow, decision: selection, step: step)
      return nil
    end

    ProviderRouting::HoldAdmission.apply!(workflow: workflow, decision: selection, step: step)
    if selection.candidate&.reviewer_target
      step.update!(details: step.details.to_h.merge("reviewer_target" => selection.candidate.reviewer_target))
    end
    selection.candidate
  end

  def self.reauthorized_reviewer_target(step, target)
    return nil if target.blank?

    workflow = step.workflow
    refreshed = ReviewerTargets.snapshot(
      target,
      owner: workflow.job.owner_user || workflow.job.user,
      repository: workflow.job.repository
    )
    step.update!(details: step.details.to_h.merge("reviewer_target" => refreshed)) if refreshed != target
    refreshed
  end

  def self.provider_task_key_for(step, workflow)
    step_specific_provider_task_key?(step, workflow) ? step.kind : workflow.trigger_kind
  end

  def self.step_specific_provider_task_key?(step, workflow)
    return false if step.blank?
    return false unless Step::AGENTIC_KINDS.include?(step.kind)
    return true if Step::Kind.fetch(step.kind).reviewer_target_required

    ProviderRouting::Resolver.rule_configured?(
      job: workflow.job,
      task_key: step.kind,
      trigger: provider_invocation_for(step),
      workflow_trigger_kind: workflow.trigger_kind,
      include_default: false
    )
  end

  def self.provider_invocation_for(step)
    return nil if step.blank?

    { type: "step", kind: step.kind }
  end

  def self.workflow_has_agentic_run?(workflow)
    workflow.steps
      .joins(:runs)
      .where(steps: { kind: Step::AGENTIC_KINDS })
      .exists?
  end

  def self.schedule_blocked_work_unit_recheck!(workflow, gate_result)
    WorkUnits::Launcher.schedule_blocked_recheck!(workflow, gate_result)
  end

  def self.provider_availability_deferred?(step, workflow, candidate: nil)
    provider_availability_decision(step, workflow, candidate: candidate)&.pause? || false
  end

  # The provider pause's decision for starting `step`, or nil when the pause
  # does not gate it. A pausing decision has already recorded the deferral
  # and scheduled its recheck.
  def self.provider_availability_decision(step, workflow, candidate: nil)
    return nil unless provider_pause_applies?(step)
    unless ProviderAvailabilityPause.gates_step?(step, workflow: workflow)
      clear_start_blocked!(workflow, PROVIDER_AVAILABILITY_BLOCK_REASON)
      return nil
    end

    provider_pause = ProviderAvailabilityPause.for_step(step, workflow: workflow, candidate: candidate)
    apply_provider_failover!(workflow, provider_pause) if provider_pause.workflow_failover? && !step_specific_provider_task_key?(step, workflow)
    unless provider_pause.pause?
      clear_start_blocked!(workflow, PROVIDER_AVAILABILITY_BLOCK_REASON)
      return provider_pause
    end

    backoff = provider_pause.retry_at ? provider_pause.retry_at - Time.current : PHASE_ADMISSION_RECHECK_DELAY
    details = provider_pause.details.merge(
      "phase_step_id" => step.id,
      "phase_step_kind" => step.kind,
      "phase_step_position" => step.position
    )
    record_pause!(
      workflow,
      PROVIDER_AVAILABILITY_BLOCK_REASON,
      backoff: [ backoff, PHASE_ADMISSION_RECHECK_DELAY.to_i ].max.seconds,
      details: details
    )
    append_provider_availability_deferral_log!(workflow, step, provider_pause)
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, step.id, wait_until: provider_pause.retry_at, priority: workflow.solid_queue_priority)
    provider_pause
  end

  def self.provider_pause_applies?(step)
    step.runs.none? && !step.details.to_h["panel_execution"]
  end

  # The provider a started Workflow's agentic Step fails over to when the
  # Workflow's provider is unavailable and routing names an available
  # fallback (ProviderAvailabilityPause#routed_step_failover). The gate
  # admits such a Step because it will not spend the paused provider, so the
  # Run must really go to the fallback -- also on a resume that skips phase
  # admission after the WorkUnit gate passed. Step-specific routing chooses
  # its provider in run_provider_candidate_for and needs nothing here.
  def self.routed_step_failover_candidate(step, workflow, candidate, decision: nil)
    return nil unless provider_pause_applies?(step)
    return nil unless Step::AGENTIC_KINDS.include?(step.kind)
    return nil if step.details.to_h["panel_member"]
    return nil unless workflow.runs.exists?
    return nil if step_specific_provider_task_key?(step, workflow)

    decision ||= ProviderAvailabilityPause.for_step(step, workflow: workflow, candidate: candidate)
    selected = decision.step_failover_candidate
    return nil unless selected

    append_provider_step_failover_log!(workflow, step, candidate, selected, decision)
    selected
  end

  def self.append_provider_step_failover_log!(workflow, step, original, selected, decision)
    run = step.previous_step&.latest_run ||
      Run.joins(:step).where(steps: { workflow_id: workflow.id }).order(:created_at).last
    return unless run

    JobLog.append!(
      run: run,
      kind: "system",
      chunk: "provider availability: #{original.provider} unavailable before #{step.kind} (#{decision.reason}); " \
        "routing sends this step to #{selected.provider}"
    )
  end

  def self.panel_execution_payload(panel)
    {
      "panel_id" => "routing-rule-#{panel.routing_resolution.matched_rule.id}",
      "members" => panel.available_members,
      "dropped_members" => panel.unavailable_members,
      "consensus" => panel.consensus,
      "on_unavailable" => panel.on_unavailable,
      "min_members" => panel.min_members,
      "disposition" => panel.disposition
    }
  end

  def self.capability_worker_deferred?(step, workflow, backoff:)
    return false if step.runs.any?

    decision = RunQueueResolver.resolve_candidate(workflow: workflow, step: step)
    record_run_queue_admission_decision!(workflow, decision)
    unless decision.blocked?
      clear_start_blocked!(workflow, RunQueueResolver::BLOCKED_OUTCOME)
      return false
    end

    # The compact form: the full details carry every live worker's
    # capability report, hundreds of kilobytes on a large pool, and this is
    # stored on the Workflow and its WorkUnit and re-read on every recheck.
    details = decision.history_details.merge(
      "reason" => decision.blocked_reason,
      "phase_step_id" => step.id,
      "phase_step_kind" => step.kind,
      "phase_step_position" => step.position
    )
    # A landing already under way never parks: parking gives up the landing slot
    # while the landing is still mid-way. Fail it and hold it until a capable
    # worker is live (LandingCapabilityHold); it keeps its approval. One that has
    # not started parks as a WAIT below, like any other start refusal.
    if workflow.landing_workflow? && !workflow.queued_landing_before_first_run?
      LandingCapabilityHold.record!(workflow, decision, step: step)
      fail_in_flight_landing_workflow!(
        workflow,
        "#{LandingFailureCode::NO_CAPABLE_WORKER}: no live worker can run #{step.kind} " \
          "(requires #{decision.requirements.to_h.to_json})",
        details: details,
        failure_code: LandingFailureCode::NO_CAPABLE_WORKER
      )
      return true
    end

    if start_blocked_backoff_active?(workflow, RunQueueResolver::BLOCKED_OUTCOME)
      return true
    end

    record_start_blocked!(
      workflow,
      RunQueueResolver::BLOCKED_OUTCOME,
      backoff: backoff,
      details: details
    )
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, step.id, wait: backoff, priority: workflow.solid_queue_priority)
    true
  end

  def self.record_run_queue_admission_decision!(workflow, decision)
    # The Workflow's ancestry before writing it (NY40): admission continues
    # into the WorkUnit and Job in the same transaction.
    Lineage.lock!(workflow)
    current = workflow.artifacts || {}
    entry = decision.details.merge(
      "blocked" => decision.blocked?,
      "blocked_reason" => decision.blocked_reason,
      "decided_at" => Time.current.iso8601
    ).compact
    workflow.update!(
      artifacts: current.merge(
        "run_queue_admission_decision" => entry,
        "run_queue_admission_decisions" => (
          Array(current["run_queue_admission_decisions"]) +
            [ decision.history_details.merge(
              "blocked" => decision.blocked?,
              "blocked_reason" => decision.blocked_reason,
              "decided_at" => entry["decided_at"]
            ).compact ]
        ).last(50)
      )
    )
  end

  def self.phase_admission_deferred?(step, workflow)
    return false if step.runs.any?

    admission = WorkflowAdmissionBudget.call(workflow: workflow, step: step)
    if admission.admit?
      record_admission_decision!(workflow, admission)
      clear_start_blocked!(workflow, ADMISSION_BLOCK_REASON)
      clear_start_blocked!(workflow, PAUSE_REASON_RESOURCE_SAFETY)
      return false
    end
    return false if whole_workflow_policy_ignores_phase_delay?(admission)

    backoff = admission.delay_until ? admission_backoff(admission) : PHASE_ADMISSION_RECHECK_DELAY
    details = admission.artifact.merge(
      "phase_step_id" => step.id,
      "phase_step_kind" => step.kind,
      "phase_step_position" => step.position
    )
    hard_pause = hard_resource_pause?(admission)
    if workflow.landing_workflow? && !hard_pause
      append_phase_deferral_log!(workflow, step, admission)
      block_landing_for_admission!(
        workflow,
        backoff: backoff,
        details: details,
        extra_artifacts: {
          "workflow_admission_decision" => details,
          "workflow_admission_decided_at" => Time.current.iso8601
        }
      )
      return true
    end

    pause_reason = hard_pause ? PAUSE_REASON_RESOURCE_SAFETY : PAUSE_REASON_ADMISSION
    record_pause!(workflow, pause_reason, backoff: backoff, details: details)
    append_phase_deferral_log!(workflow, step, admission)
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, step.id, wait: backoff, priority: workflow.solid_queue_priority)
    true
  end

  def self.whole_workflow_policy_ignores_phase_delay?(admission)
    !AppSetting.workflow_admission_phase_aware? && !hard_resource_pause?(admission)
  end

  def self.hard_resource_pause?(admission)
    admission.requires_override? && admission.reason.to_s.in?(%w[worker_memory_exhausted worker_disk_exhausted])
  end

  def self.record_pause!(workflow, reason, backoff:, details: nil)
    now = Time.current
    current = workflow.artifacts || {}
    started_at = current["pause_reason"] == reason ? current["pause_started_at"] : nil
    pause_kind = case reason
    when PAUSE_REASON_RESOURCE_SAFETY then "hard_resource_pressure"
    when PROVIDER_AVAILABILITY_BLOCK_REASON then "provider_availability"
    else "workflow_admission"
    end
    artifacts = current.merge(
      "pause_reason" => reason,
      "pause_kind" => pause_kind,
      "pause_started_at" => started_at.presence || now.iso8601,
      "pause_last_seen_at" => now.iso8601,
      "pause_next_check_at" => (now + backoff).iso8601,
      "start_blocked_reason" => reason,
      "start_blocked_at" => current["start_blocked_at"].presence || now.iso8601,
      "start_blocked_last_seen_at" => now.iso8601,
      "start_blocked_next_check_at" => (now + backoff).iso8601
    )
    if details.present?
      artifacts["pause_details"] = details
      artifacts["start_blocked_details"] = details
    else
      artifacts.delete("pause_details")
      artifacts.delete("start_blocked_details")
    end
    workflow.update!(artifacts: artifacts)
    record_work_unit_blocked!(workflow, reason, blocked_until: now + backoff, details: details)
  end

  def self.record_manual_pause!(workflow, step: nil)
    now = Time.current
    current = workflow.artifacts || {}
    details = {
      "action" => "manual_unpause_required",
      "reason" => MANUAL_PAUSE_REASON
    }
    details["phase_step_id"] = step.id if step
    details["phase_step_kind"] = step.kind if step
    details["phase_step_position"] = step.position if step

    artifacts = current.merge(
      "pause_reason" => MANUAL_PAUSE_REASON,
      "pause_kind" => "manual",
      "pause_started_at" => current["pause_reason"] == MANUAL_PAUSE_REASON ? current["pause_started_at"] : now.iso8601,
      "pause_last_seen_at" => now.iso8601,
      "pause_details" => details,
      "start_blocked_reason" => MANUAL_PAUSE_REASON,
      "start_blocked_at" => current["start_blocked_reason"] == MANUAL_PAUSE_REASON ? current["start_blocked_at"] : now.iso8601,
      "start_blocked_last_seen_at" => now.iso8601,
      "start_blocked_details" => details
    ).except("pause_next_check_at", "start_blocked_next_check_at")
    workflow.update!(artifacts: artifacts)
    record_work_unit_blocked!(workflow, MANUAL_PAUSE_REASON, blocked_until: nil, details: details)
  end

  def self.record_landing_queue_pause!(workflow, step: nil)
    now = Time.current
    current = workflow.artifacts || {}
    details = {
      "action" => "resume_landing_queue",
      "reason" => LANDING_PAUSE_BLOCK_REASON
    }
    details["phase_step_id"] = step.id if step
    details["phase_step_kind"] = step.kind if step
    details["phase_step_position"] = step.position if step

    artifacts = current.merge(
      "pause_reason" => LANDING_PAUSE_BLOCK_REASON,
      "pause_kind" => "landing_queue",
      "pause_started_at" => current["pause_reason"] == LANDING_PAUSE_BLOCK_REASON ? current["pause_started_at"] : now.iso8601,
      "pause_last_seen_at" => now.iso8601,
      "pause_next_check_at" => (now + START_BLOCKED_BACKOFF).iso8601,
      "pause_details" => details,
      "start_blocked_reason" => LANDING_PAUSE_BLOCK_REASON,
      "start_blocked_at" => current["start_blocked_reason"] == LANDING_PAUSE_BLOCK_REASON ? current["start_blocked_at"] : now.iso8601,
      "start_blocked_last_seen_at" => now.iso8601,
      "start_blocked_next_check_at" => (now + START_BLOCKED_BACKOFF).iso8601,
      "start_blocked_details" => details
    )
    workflow.update!(artifacts: artifacts)
    record_work_unit_blocked!(workflow, LANDING_PAUSE_BLOCK_REASON, blocked_until: now + START_BLOCKED_BACKOFF, details: details)
  end

  def self.append_phase_deferral_log!(workflow, step, admission)
    run = step.previous_step&.latest_run ||
      Run.joins(:step).where(steps: { workflow_id: workflow.id }).order(:created_at).last
    return unless run

    label = hard_resource_pause?(admission) ? "resource safety paused" : "workflow admission delayed"
    JobLog.append!(
      run: run,
      kind: "system",
      chunk: "#{label} before #{step.kind}: #{admission.reason}"
    )
  end

  def self.append_provider_availability_deferral_log!(workflow, step, provider_pause)
    run = step.previous_step&.latest_run ||
      Run.joins(:step).where(steps: { workflow_id: workflow.id }).order(:created_at).last
    return unless run

    JobLog.append!(
      run: run,
      kind: "system",
      chunk: "provider availability paused before #{step.kind}: #{provider_pause.reason}"
    )
  end

  def self.apply_provider_failover!(workflow, provider_pause)
    workflow.with_lock do
      workflow.reload(lock: true)
      return if workflow.runs.exists?
      selected = provider_pause.failover.candidate
      return if workflow.agent_provider == selected.provider &&
        workflow.model == selected.model &&
        workflow.effort_level == selected.effort_level

      workflow.update!(
        agent_provider: selected.provider,
        model: selected.model,
        effort_level: selected.effort_level,
        artifacts: workflow.artifacts.to_h.merge("provider_failover_decision" => provider_pause.failover.artifact)
      )
    end
  end

  def self.resume_deferred_phase(workflow_id, step_id = nil, check_phase_admission: true)
    workflow = Workflow.find_by(id: workflow_id)
    return unless workflow&.queued? || workflow&.running?
    return if manually_paused?(workflow)

    step = step_id ? workflow.steps.find_by(id: step_id) : next_queued_step_without_run(workflow)
    return unless step&.awaiting_run?
    return if landing_queue_pause_deferred?(step, workflow)

    previous = step.previous_step
    if step.id == workflow.first_step&.id
      start_workflow(workflow)
    elsif distributed_parallel_grader_candidate?(workflow, step)
      # Re-enter the ready-set dispatcher so a timed capacity recheck cannot
      # bypass GraderFanoutAdmission by creating this one Run directly.
      dependency = step.depends_on_steps.max_by { |candidate| [ candidate.position, candidate.id ] }
      new(
        workflow,
        advancing_from: dependency || step.previous_step,
        check_phase_admission: check_phase_admission
      ).send(:enqueue_next_runnable_steps!)
    elsif step_id && new(workflow).send(:ready?, step)
      create_run_and_enqueue(step, workflow, check_phase_admission: check_phase_admission)
    elsif distributed_deferred_resume_ready?(workflow, step)
      create_run_and_enqueue(step, workflow, check_phase_admission: check_phase_admission)
    elsif completed_predecessor?(previous)
      advance_from(previous, check_phase_admission: check_phase_admission)
    elsif retry_until_continuation_after_failed_check?(workflow, step, previous)
      dispatcher = new(workflow, advancing_from: previous, check_phase_admission: check_phase_admission)
      create_run_and_enqueue(
        step,
        workflow,
        parent_session_id: dispatcher.send(:prior_iteration_session_id),
        check_phase_admission: check_phase_admission
      )
    end
  end

  def self.distributed_deferred_resume_ready?(workflow, step)
    return false unless Feature.distributed_workflow_dag_enabled?(workflow.job.repository)

    new(workflow).send(:ready?, step)
  end

  def self.distributed_parallel_grader_candidate?(workflow, step)
    step.kind.in?(%w[grader preflight_grader]) &&
      step.placement_policy == Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT &&
      Feature.distributed_workflow_dag_enabled?(workflow.job.repository)
  end

  def self.completed_predecessor?(step)
    step&.succeeded? || step&.skipped?
  end

  # Explicit dependency edges are authoritative when a Step has them: a
  # collector's next_step predecessor is only the last grader in the chain,
  # and treating its completion as readiness reported the collector as a
  # stranded handoff every minute while sibling graders were still running.
  def self.deferred_phase_handoff_ready?(step)
    return false unless step&.queued?

    dependencies = step.depends_on_steps
    return handed_off_predecessor?(step.previous_step) if dependencies.empty?
    return step.dependencies_settled? if step.kind.in?(%w[grader_collect preflight_grader_collect])

    dependencies.all? { |dependency| handed_off_predecessor?(dependency) }
  end

  # The immutable-HEAD barrier cancels an in-flight review it superseded
  # without cascading, precisely so the chain behind it continues. Treat that
  # cancellation as a handoff: otherwise the next panel member waited forever
  # behind it, invisible to the reconciler, while every later Step stayed
  # queued -- several Jobs sat "running" for a day with nothing running.
  def self.handed_off_predecessor?(step)
    completed_predecessor?(step) || superseded_review_cancellation?(step)
  end

  def self.superseded_review_cancellation?(step)
    step&.cancelled? && step.details.to_h["review_evidence_superseded"] == true
  end

  def self.retry_until_continuation_after_failed_check?(workflow, step, previous)
    return false unless previous&.failed?
    return false unless previous.next_step_id == step.id
    return false unless step.loop_id.present? && previous.loop_id == step.loop_id
    return false unless step.iteration == previous.iteration + 1

    dispatcher = new(workflow, advancing_from: previous)
    loop_node = dispatcher.send(:loop_node_for, previous)
    return false unless loop_node&.fetch("type", nil) == "retry_until"

    Array(loop_node["repair"]).map(&:to_s).include?(step.kind)
  end

  def self.next_queued_step_without_run(workflow)
    workflow.steps.order(:position).detect(&:awaiting_run?)
  end

  def self.fail_from(step)
    new(step.workflow, advancing_from: step).fail!
  end

  def self.loop_iteration_budget_remaining?(step)
    return false unless step&.loop_id.present?
    return false unless Step::Kind.fetch(step.kind).fail_policy == :loop_iteration

    dispatcher = new(step.workflow, advancing_from: step)
    loop_node = dispatcher.send(:loop_node_for, step)
    return false unless loop_node

    step.iteration < dispatcher.send(:loop_max_iterations, loop_node)
  rescue ArgumentError
    false
  end

  def self.log_prepare_skip(run, workflow)
    reason = workflow.artifact("prepare_skipped_reason")
    return unless reason

    message = case reason
    when "repository_configuration"
      "prepare skipped via repository configuration"
    when "issue_label"
      "prepare skipped via '#{Workflows::SKIP_PREPARE_LABEL}' label"
    else
      "prepare skipped"
    end
    JobLog.append!(run: run, chunk: message, kind: "system")
  end

  def initialize(workflow, advancing_from: nil, check_phase_admission: true)
    @workflow = workflow
    @from_step = advancing_from
    @check_phase_admission = check_phase_admission
  end

  def advance!
    if @from_step&.succeeded? && Workflows::ImmutableReviewHeadBarrier::MUTATION_KINDS.include?(@from_step.kind)
      if (review_kind = exhausted_review_repair_without_validation)
        Workflows::ImmutableReviewHeadBarrier.invalidate_stale_evidence!(@workflow)
        Workflows::ImmutableReviewHeadBarrier.record_budget_exhaustion!(@workflow, @from_step, review_kind)
      end
      Workflows::ImmutableReviewHeadBarrier.refresh_required_reviews!(@workflow, @from_step)
    end
    LandingRepairOutcome.verify_latest_no_change!(@from_step) if successful_landing_grader_collect?
    clear_recovered_grader_loop_attention!
    return if handle_successful_review_loop_iteration
    return if handle_successful_step_advance_handler

    enqueue_next_runnable_steps!
  end

  def successful_landing_grader_collect?
    return false unless @from_step&.kind == "grader_collect" && @from_step.succeeded?
    return false unless @from_step.loop_id.present? && @workflow.landing_workflow?

    loop_node = loop_node_for(@from_step)
    loop_node&.fetch("type", nil) == "retry_until" &&
      Array(loop_node["repair"]).map(&:to_s) == [ "landing_fix" ]
  rescue KeyError
    false
  end

  def enqueue_next_runnable_steps!
    # A step that asked to close this Workflow's own Job was its final act:
    # skip the rest and finish, so the closure is applied on completion.
    return finish_after_own_job_closure! if @workflow.own_job_closure_pending?

    next_steps = find_next_runnables

    # Never start a step for a closed Job (the start-time guard in
    # .start_workflow, applied at every step boundary). A Workflow with
    # nothing left to start still finishes normally below.
    if next_steps.any? && self.class.job_closed_for_execution?(@workflow)
      self.class.cancel_unstartable_closed_job_workflow!(@workflow)
      return nil
    end

    if next_steps.any?
      # Idempotency: failure propagation fires fail_from twice
      # (once from Steps::LifecyclePropagation, once explicitly from
      # Run failure propagation). For grader Steps that
      # advance-on-fail, both calls would try to create a Run on
      # the same next_step. Skip if already materialized.
      runnable_steps = next_steps.reject { |step| step.runs.active.exists? }
      return if runnable_steps.empty?
      return if runnable_steps.any? { |step| manually_paused_before_next_step?(step) }
      return if runnable_steps.any? { |step| landing_queue_paused_before_next_step?(step) }

      created_runs = if runnable_steps.all? { |step| parallel_grader_step?(step) }
        create_admitted_parallel_grader_runs(runnable_steps)
      else
        runnable_steps.filter_map do |step|
          create_run_or_defer_on_lock_conflict(step)
        end
      end
      return if created_runs.empty?

      dispatch_parallel_inline_runs!(created_runs)
      created_runs.first
    elsif downstream_work_pending?
      nil
    else
      finish_workflow!
    end
  end

  DISPATCH_LOCK_CONFLICTS = [ ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked ].freeze
  DISPATCH_LOCK_RETRY_DELAY = 5.seconds

  # Advancing usually runs inside a finishing Run's failure or success
  # propagation. When several graders of one fan-out finish together they
  # all queue on the workflow row to dispatch the next step, and the slowest
  # can wait past the database's lock timeout. Raising here turned a grader
  # that had already recorded its real result into a "Lock wait timeout"
  # failure -- the collect step then read an infrastructure timeout instead
  # of the actual test failure -- and left the next step without a Run. A
  # lock conflict only means "not now": hand the step to the phase-admission
  # job, which retries the dispatch with backoff.
  def create_run_or_defer_on_lock_conflict(step)
    self.class.create_run_and_enqueue(step, @workflow, check_phase_admission: @check_phase_admission)
  rescue *DISPATCH_LOCK_CONFLICTS => e
    Rails.logger.warn(
      "[StepDispatcher] #{e.class} dispatching Step ##{step.id} (#{step.kind}) for Workflow ##{@workflow.id}; " \
      "retrying through phase admission in #{DISPATCH_LOCK_RETRY_DELAY.inspect}"
    )
    WorkflowPhaseAdmissionJob.enqueue_once(@workflow.id, step.id, wait: DISPATCH_LOCK_RETRY_DELAY, force: true)
    nil
  end

  def skip_current_retry_until_check_steps!(step:, artifact_key:, reason:)
    return false unless step.loop_id.present?

    loop_node = loop_node_for(step)
    return false unless loop_node&.fetch("type") == "retry_until"

    check_kinds = Array(loop_node["check"]).map(&:to_s)
    continuation = nil
    skipped = []

    # Ancestry first, top down (NY40): skipping the check Steps rolls up to
    # the Workflow. Then reloaded as with_lock would.
    Workflow.transaction do
      Lineage.lock!(@workflow)
      @workflow.reload(lock: true)
      Step.transaction do
        cursor = step.next_step
        while cursor &&
            cursor.loop_id == step.loop_id &&
            cursor.iteration == step.iteration &&
            check_kinds.include?(cursor.kind)
          if cursor.may_skip?
            cursor.skip_with_reason!(reason)
            skipped << cursor
          end
          cursor = cursor.next_step
        end
        continuation = cursor

        @workflow.set_artifact!(
          artifact_key,
          @workflow.artifact(artifact_key).to_h.merge(
            "skipped_check_step_ids" => skipped.map(&:id),
            "continued_at" => Time.current.iso8601
          )
        )

        if continuation&.queued? && continuation.runs.none? && !paused_before_next_step?(continuation)
          self.class.create_run_and_enqueue(continuation, @workflow)
        elsif continuation.nil?
          finish_workflow!
        end
      end
    end

    true
  end

  def fail!
    return if @workflow.terminal?

    # The step kind's own opinion, stated as a Remediation action so this
    # dispatch and the reconciler name the same outcomes. No step-kind opinion
    # means the try branches get their say, then the workflow fails.
    case @from_step && Step::Kind.remediation_for(@from_step.kind)&.action
    when :advance
      advance!
    when :retry_step
      handle_loop_iteration
    else
      return if retry_step_after_infrastructure_failure!
      return if handle_try_failure

      hard_fail_workflow!
    end
  end

  # A step kind with no fail_policy hard-fails the workflow. That is right for
  # work that was judged and found wanting, and wrong for a worker that
  # disappeared underneath it: a deploy restarting a worker mid-`grader_fanout`
  # killed whole merge trains, because the dispatch keys on the step kind alone
  # and never looked at the run, which was already classified as retryable
  # infrastructure.
  #
  # Only the hard-fail branch is affected. Kinds that advance (`grader`) or
  # drive a loop (`grader_collect`) already have their own handling for a dead
  # worker and keep it unchanged.
  def retry_step_after_infrastructure_failure!
    step = @from_step
    return false unless step&.failed?
    return false unless retryable_infrastructure_failure?(step)
    return false if step.runs.count > INFRASTRUCTURE_STEP_RETRY_LIMIT
    # A rerun that failed exactly like the run before it is not a passing
    # blip: fail the Workflow and let the auto-retry ladder start a fresh
    # one, against a budget it shares with these reruns.
    return false if Runs::RepeatedFailure.stop_in_place?(step.runs.reorder(id: :desc).first)

    if (delay = provider_transient_retry_delay(step))
      return retry_step_after_provider_backoff!(step, delay)
    end

    step.reopen!
    step.save!
    self.class.create_run_and_enqueue(step, @workflow)
    true
  end

  # A provider error that is transient usually means an outage, and an outage
  # outlives an immediate rerun: a main-branch repair's implement step burned
  # all three attempts inside a four-minute burst of provider server errors,
  # failing the workflow right after a completed preflight. Wait before each
  # rerun instead, and say when, so the reconciler does not start it early.
  PROVIDER_TRANSIENT_RETRY_DELAYS = [ 1.minute, 3.minutes ].freeze
  RETRY_NOT_BEFORE_DETAIL = "retry_not_before".freeze

  def provider_transient_retry_delay(step)
    classification = step.runs.reorder(id: :desc).first&.run_failure_classification&.classification
    return nil unless classification == "provider_transient"

    PROVIDER_TRANSIENT_RETRY_DELAYS[step.runs.count - 1] || PROVIDER_TRANSIENT_RETRY_DELAYS.last
  end

  def retry_step_after_provider_backoff!(step, delay)
    not_before = Time.current + delay
    step.reopen!
    step.details = step.details.to_h.merge(RETRY_NOT_BEFORE_DETAIL => not_before.iso8601)
    step.save!
    WorkflowPhaseAdmissionJob.enqueue_once(
      @workflow.id, step.id, wait_until: not_before, priority: @workflow.solid_queue_priority, force: true
    )
    true
  end

  def retryable_infrastructure_failure?(step)
    step.runs.reorder(id: :desc).first&.run_failure_classification&.retryable == true
  end

  private

  def exhausted_review_repair_without_validation
    return unless @from_step.loop_id.present?

    loop_node = loop_node_for(@from_step)
    return unless loop_node&.fetch("type", nil) == "loop"

    expected_review_kind = loop_step_kinds(loop_node).last
    snapshot = Array(@workflow.artifact("review_gate_contributions")).find do |candidate|
      candidate["step_kind"] == expected_review_kind
    end
    return unless snapshot&.fetch("required", true) == true

    reviewed_sha = @workflow.steps.reorder(position: :desc, id: :desc).detect do |candidate|
      Workflows::ImmutableReviewHeadBarrier.effective_review_kind(candidate) == expected_review_kind &&
        candidate.details.to_h["reviewed_head_sha"].present?
    end&.details&.to_h&.fetch("reviewed_head_sha", nil)
    repaired_sha = Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha(@workflow)
    return if reviewed_sha.blank? || repaired_sha.blank? || reviewed_sha == repaired_sha

    next_step = @from_step.next_step
    return expected_review_kind unless next_step

    expected_review_kind if Workflows::ImmutableReviewHeadBarrier.effective_review_kind(next_step) != expected_review_kind
  rescue ArgumentError
    nil
  end

  def clear_recovered_grader_loop_attention!
    return unless @from_step&.kind == "grader_collect"
    return unless @from_step.succeeded?

    @workflow.job.clear_needs_attention!(reason: GraderLoopProgress::NO_PROGRESS_REASON)
  end

  def handle_successful_step_advance_handler
    return false unless @from_step

    Step::Kind.fetch(@from_step.kind).advance_handler_class&.call(
      dispatcher: self,
      workflow: @workflow,
      step: @from_step
    ) == true
  rescue ArgumentError
    false
  end

  # A reviewer step ends its loop by verdict. Which artifact the verdicts land
  # in, which of them exit, and what to record when they do are declared by the
  # step kind (Step::Kind#review_gate) rather than named here -- this method
  # had one hardcoded copy per reviewer, so a third reviewer cost a third copy.
  def handle_successful_review_loop_iteration
    return false unless @from_step&.loop_id.present?

    effective_review_kind = @from_step.details.to_h["panel_review_kind"].presence || @from_step.kind
    gate = Step::Kind.review_gate_for(effective_review_kind)
    return false unless gate

    stamp_review_artifact!(gate.fetch(:artifact_key))
    apply_review_outcome_override!(gate.fetch(:artifact_key), effective_review_kind) if @from_step.kind == effective_review_kind

    loop_node = loop_node_for(@from_step)
    return false unless loop_node&.fetch("type") == "loop"
    return false unless loop_step_kinds(loop_node).last == effective_review_kind
    return false if @from_step.review_panel_participant?

    if review_loop_exit?(gate.fetch(:artifact_key), gate.fetch(:exit_verdicts))
      exit_review_loop!(loop_node, cancellation_reason: gate.fetch(:cancellation_reason))
    else
      # needs_work always gets a repair reaction, unconditionally --
      # regardless of remaining review budget. enqueue_next_loop_iteration!
      # (via final_review_iteration?) decides whether that repair also gets
      # a trailing review: only when review budget remains.
      enqueue_next_loop_iteration!(loop_node)
    end
    true
  end

  def review_loop_exit?(artifact_key, exit_verdicts)
    entry = @workflow.artifacts&.dig(artifact_key)&.last
    verdict = entry&.fetch("effective_verdict", nil) || entry&.fetch("verdict", nil)
    exit_verdicts.include?(verdict)
  end

  def stamp_review_artifact!(artifact_key)
    sha = @from_step.details.to_h["reviewed_head_sha"]
    return if sha.blank?

    ReviewEvidence::ArtifactUpdate.call!(workflow: @workflow, artifact_key:) do |entries|
      index = entries.rindex do |entry|
        entry["iteration"].to_i == @from_step.iteration && entry["reviewed_head_sha"].blank?
      end
      next unless index

      entries[index] = entries[index].merge("reviewed_head_sha" => sha)
    end
  end

  def apply_review_outcome_override!(artifact_key, review_kind)
    ReviewEvidence::ArtifactUpdate.call!(workflow: @workflow, artifact_key:) do |entries|
      index = entries.rindex { |entry| entry["iteration"].to_i == @from_step.iteration && !entry["aggregate"] }
      next unless index

      entry = entries[index]
      reviewed_head_sha = entry["reviewed_head_sha"].presence || @from_step.details.to_h["reviewed_head_sha"]
      effective = WorkflowOutcomeOverrides::ReviewVerdict.apply!(
        workflow: @workflow, collector_step: @from_step, review_kind:,
        panel_id: entry["panel_id"], reviewed_head_sha:, vote: entry
      )
      entries[index] = effective unless effective == entry
    end
  end

  # The step right after this loop is only skippable when it's another
  # redundant run of this loop's own agent_step -- a pass this exit no
  # longer needs since the reviewer just approved. Every review loop
  # (adversarial_review, visual_review) and the grader retry loop that
  # follows them are now review/check-first everywhere: the agent step
  # that produced the work to review/grade always ran before the loop
  # (as a bare leading step, or as the previous loop's own last repair),
  # so no loop's iteration 1 is ever a redundant agent_step waiting right
  # after this one. This stays as a defensive no-op rather than a live
  # path, in case a future call site reintroduces that shape.
  def exit_review_loop!(loop_node, cancellation_reason:)
    next_node = @from_step.next_step
    agent_kind = loop_step_kinds(loop_node).first
    redundant_agent_step = next_node if next_node&.kind == agent_kind

    cancel_and_skip_to_next!(
      implement_step: redundant_agent_step,
      fallback_continuation: next_node,
      cancellation_reason: cancellation_reason
    )
  end

  def cancel_and_skip_to_next!(implement_step:, cancellation_reason:, fallback_continuation: nil)
    continuation = implement_step ? implement_step.next_step : fallback_continuation
    return unless continuation

    # Ancestry first, top down (NY40): the new Steps' Runs roll up to the
    # WorkUnit, intent and Job.
    Workflow.transaction do
      Lineage.lock!(@workflow)
      @workflow.reload(lock: true)
      Step.transaction do
        implement_step.skip_with_reason!(cancellation_reason) if implement_step&.may_skip?

        if continuation.queued? && continuation.runs.none? && !paused_before_next_step?(continuation)
          self.class.create_run_and_enqueue(continuation, @workflow)
        end
      end
    end
  end

  def handle_loop_iteration
    loop_match = loop_match_for(@from_step)
    loop_node = loop_match.fetch(:node)
    unless loop_node
      record_grader_loop_decision!("grader_loop_no_matching_node", loop_match: loop_match)
      return hard_fail_workflow!
    end

    max_iterations = loop_max_iterations(loop_node)
    landing_decision = landing_repair_decision(loop_node, max_iterations)
    if landing_decision&.fetch(:stop, false)
      summary = landing_decision.fetch(:summary)
      record_grader_loop_decision!(
        summary.fetch("reason"), loop_match: loop_match, max_iterations: max_iterations
      )
      return stop_landing_repair_loop!(summary)
    end

    if landing_decision&.fetch(:continue, false) || @from_step.iteration < max_iterations
      progress = GraderLoopProgress.record_failure!(workflow: @workflow, collect_step: @from_step)
      if progress.stop? && !landing_decision&.fetch(:ignore_generic_no_progress, false)
        record_grader_loop_decision!(
          GraderLoopProgress::NO_PROGRESS_REASON,
          loop_match: loop_match,
          max_iterations: max_iterations,
          progress: progress
        )
        return stop_non_progressing_grader_loop!(progress.payload)
      end

      record_grader_loop_decision!(
        "grader_loop_repair_enqueued",
        loop_match: loop_match,
        max_iterations: max_iterations,
        progress: progress
      )
      enqueue_next_loop_iteration!(loop_node)
    elsif @from_step.succeeded?
      record_grader_loop_decision!(
        "grader_loop_checks_succeeded",
        loop_match: loop_match,
        max_iterations: max_iterations
      )
      advance_to_next_runnable!
    else
      record_landing_budget_summary!(loop_node, max_iterations)
      record_grader_loop_decision!(
        "grader_loop_budget_exhausted",
        loop_match: loop_match,
        max_iterations: max_iterations
      )
      exhaust_loop!(loop_node)
    end
  end

  def record_landing_budget_summary!(loop_node, repair_limit)
    return unless loop_node["type"] == "retry_until"
    return unless Array(loop_node["repair"]).map(&:to_s) == [ "landing_fix" ]

    summary = LandingRepairOutcome.record_summary!(
      workflow: @workflow,
      loop_id: @from_step.loop_id,
      repair_limit: repair_limit,
      reason: "landing_repair_budget_exhausted"
    )
    @workflow.set_artifact!("failure_summary", summary)
  end

  def landing_repair_decision(loop_node, repair_limit)
    return unless loop_node["type"] == "retry_until"
    return unless Array(loop_node["repair"]).map(&:to_s) == [ "landing_fix" ]
    return unless @from_step.kind == "grader_collect"

    if skip_repair_for_transient_grader_failure?(@from_step, loop_node)
      LandingRepairOutcome.record_flaky_retry!(@from_step)
    end
    counters = LandingRepairOutcome.counters(workflow: @workflow, loop_id: @from_step.loop_id)

    reason = if counters["no_progress_attempts"] >= LandingRepairOutcome::NO_PROGRESS_LIMIT
      "landing_repair_no_progress_exhausted"
    elsif counters["flaky_retries"] > LandingRepairOutcome::FLAKY_RETRY_LIMIT &&
        skip_repair_for_transient_grader_failure?(@from_step, loop_node)
      "landing_repair_flaky_retry_exhausted"
    end
    if reason
      summary = LandingRepairOutcome.record_summary!(
        workflow: @workflow, loop_id: @from_step.loop_id, repair_limit: repair_limit, reason: reason
      )
      return { stop: true, summary: summary }
    end

    repair_budget_remaining = counters["repair_iterations"] < repair_limit
    no_op_retry = counters["outcomes"].last&.fetch("outcome", nil) == "inconclusive_no_op"
    flaky_retry = skip_repair_for_transient_grader_failure?(@from_step, loop_node)
    {
      continue: repair_budget_remaining,
      ignore_generic_no_progress: no_op_retry || flaky_retry
    }
  end

  def stop_landing_repair_loop!(summary)
    reason = summary.fetch("reason")
    @workflow.set_artifact!("failure_summary", summary)
    cancel_post_loop_steps!(reason)
    @workflow.increment!(:failure_count)
    hard_fail_workflow!(reason)
  end

  def advance_to_next_runnable!
    enqueue_next_runnable_steps!
  end

  def stop_non_progressing_grader_loop!(payload)
    cancel_post_loop_steps!(GraderLoopProgress::NO_PROGRESS_REASON)
    @workflow.increment!(:failure_count)
    hard_fail_workflow!(GraderLoopProgress::NO_PROGRESS_REASON)
    Rails.logger.warn(
      "[StepDispatcher] workflow #{@workflow.id} stopped grader retry loop without progress: " \
      "#{payload.to_h.fetch('explanation', GraderLoopProgress::NO_PROGRESS_REASON)}"
    )
  end

  def loop_node_for(step)
    loop_match_for(step).fetch(:node)
  end

  def loop_match_for(step)
    # Runtime-inserted Steps aren't part of the static chain_template --
    # Steps::GraderFanout materializes one `grader` Step per configured grader.
    # Drop them before comparing so the template "[implement, grader_fanout,
    # grader_collect]" matches the actual materialized "[implement,
    # grader_fanout, grader_a, grader_b, …, grader_collect]".
    #
    # Which kinds those are is declared on the step kind, so a second
    # fan-out step kind is a registry entry rather than another name here.
    iteration_steps = Workflows::StepPreloader.sorted(
      @workflow.steps.where(loop_id: step.loop_id, iteration: step.iteration)
    )
    actual_kinds = iteration_steps.map(&:kind)
    inserted = Step::Kind.runtime_inserted_kinds
    comparable_kinds = iteration_steps.reject { |candidate| candidate.details.to_h["panel_member"] }
                                      .map(&:kind)
                                      .reject { |kind| inserted.include?(kind) }
    candidates = loop_node_candidates
    node = candidates.find { |candidate| loop_node_matches?(candidate, comparable_kinds) }

    {
      node: node,
      actual_step_kinds: actual_kinds,
      comparable_step_kinds: comparable_kinds,
      candidate_expected_step_kinds: candidates.map { |candidate| loop_node_match_payload(candidate) }
    }
  end

  def loop_node_candidates
    workflow_template_nodes.select { |node| %w[ loop retry_until ].include?(node["type"]) }
  end

  def loop_node_matches?(node, actual_kinds)
    case node["type"]
    when "loop"
      full_steps = Array(node["steps"]).map(&:to_s)

      # A loop's materialized shape varies by iteration: just the review
      # step (iteration 1), the full agent+review pair (middle iterations,
      # inserted unconditionally on a needs_work verdict), or just the
      # agent step (the final, budget-exhausted iteration — see
      # StepDispatcher#enqueue_next_loop_iteration!).
      actual_kinds == full_steps || actual_kinds == [ full_steps.last ] || actual_kinds == [ full_steps.first ]
    when "retry_until"
      check_steps = Array(node["check"]).map(&:to_s)
      actual_kinds == check_steps || actual_kinds == loop_step_kinds(node)
    else
      false
    end
  end

  def loop_max_iterations(loop_node)
    loop_node["max_iterations"].presence || AppSetting.grade_max_iterations
  end

  def loop_step_kinds(loop_node)
    case loop_node["type"]
    when "loop"
      Array(loop_node["steps"]).map(&:to_s)
    when "retry_until"
      Array(loop_node["repair"]).map(&:to_s) + Array(loop_node["check"]).map(&:to_s)
    else
      []
    end
  end

  def loop_node_expected_step_kind_sets(loop_node)
    case loop_node["type"]
    when "loop"
      full_steps = Array(loop_node["steps"]).map(&:to_s)
      [ full_steps, [ full_steps.last ], [ full_steps.first ] ].uniq
    when "retry_until"
      [ Array(loop_node["check"]).map(&:to_s), loop_step_kinds(loop_node) ].uniq
    else
      []
    end
  end

  def loop_node_match_payload(loop_node)
    {
      "type" => loop_node["type"],
      "id" => loop_node["id"],
      "expected_step_kinds" => loop_node_expected_step_kind_sets(loop_node),
      "max_iterations" => loop_max_iterations(loop_node)
    }.compact
  end

  def record_grader_loop_decision!(reason_key, loop_match:, max_iterations: nil, progress: nil)
    loop_node = loop_match.fetch(:node)
    metadata = {
      "outcome" => reason_key,
      "loop_id" => @from_step.loop_id,
      "iteration" => @from_step.iteration,
      "max_iterations" => max_iterations || (loop_max_iterations(loop_node) if loop_node),
      "loop_node_matched" => loop_node.present?,
      "actual_step_kinds" => loop_match.fetch(:actual_step_kinds),
      "comparable_step_kinds" => loop_match.fetch(:comparable_step_kinds),
      "candidate_expected_step_kinds" => loop_match.fetch(:candidate_expected_step_kinds),
      "matched_node" => (loop_node_match_payload(loop_node) if loop_node),
      "progress" => progress && {
        "verdict" => progress.stop? ? "stop" : "continue",
        "stop" => progress.stop?,
        "payload" => progress.payload
      },
      "landing_repair" => (@from_step.loop_id && LandingRepairOutcome.counters(
        workflow: @workflow, loop_id: @from_step.loop_id
      ))
    }.compact

    WorkflowActivity.record!(
      event_type: "grader_loop_decision",
      source: "step_dispatcher",
      workflow: @workflow,
      step: @from_step,
      reason_key: reason_key,
      severity: reason_key.in?([ "grader_loop_repair_enqueued", "grader_loop_checks_succeeded" ]) ? "info" : "warn",
      message: "#{@workflow.slug} grader loop decision: #{reason_key}.",
      metadata: metadata
    )
  end

  # The final iteration of a loop (review budget exhausted) drops the
  # trailing review step — it's the last repair attempt, and there's no
  # review left in the budget to act on further feedback. `iteration` here
  # is the iteration number about to be materialized (current review's
  # iteration + 1), so `>` (not `==`) is what actually bounds it to the
  # configured number of review opinions: with `max_iterations: 2`, the
  # repair inserted after review 1 (iteration 2) still gets a trailing
  # review, and only the repair inserted after review 2 (iteration 3) is
  # final. See Workflows::Loop.
  def final_review_iteration?(loop_node, iteration)
    loop_node["type"] == "loop" && iteration > loop_max_iterations(loop_node)
  end

  def handle_try_failure
    try_node = try_node_for(@from_step)
    return false unless try_node

    failure_code = try_failure_code(@from_step)
    branch_nodes = Array(try_node.dig("on_failure", failure_code))
    return false if failure_code.blank? || branch_nodes.empty?

    if @from_step.details.to_h["try_branch_expanded"]
      return true
    end

    enqueue_try_failure_branch!(branch_nodes, failure_code)
    true
  end

  # A branch bounds its own recovery by nesting: its deepest Step is plain, not
  # a Try. A Step without a try_id falls back to any Try of its kind (for
  # Steps created before try_id existed), so a plain Step a branch inserted is
  # marked and never matches one, or it re-expands a Try of the same kind and
  # the bound never holds.
  def try_node_for(step)
    try_id = step.details.to_h["try_id"]
    return nil if try_id.blank? && step.details.to_h[BRANCH_PLAIN_STEP]

    workflow_template_nodes.find do |node|
      next false unless node["type"] == "try"
      next false unless node["step"].to_s == step.kind

      try_id.blank? || node["id"] == try_id
    end
  end

  def try_failure_code(step)
    step.details.to_h["failure_code"].presence
  end

  def enqueue_try_failure_branch!(branch_nodes, failure_code)
    # Ancestry first, top down (NY40): the new Steps' Runs roll up to the
    # WorkUnit, intent and Job.
    Workflow.transaction do
      Lineage.lock!(@workflow)
      @workflow.reload(lock: true)
      @from_step.reload(lock: true)
      next if @from_step.details.to_h["try_branch_expanded"]

      Step.transaction do
        continuation = @from_step.next_step
        insertion_position = @from_step.position + 1
        step_count = branch_nodes.sum { |node| materialized_step_kinds_for(node).size }
        shift_steps_after_branch!(from_position: insertion_position, by: step_count)
        new_steps = materialize_branch_steps!(branch_nodes, insertion_position)

        ([ @from_step ] + new_steps).each_cons(2) { |step, next_step| step.update!(next_step_id: next_step.id) }
        new_steps.last.update!(next_step_id: continuation&.id)

        @from_step.update!(
          details: @from_step.details.to_h.merge(
            "try_branch_expanded" => true,
            "try_branch_failure_code" => failure_code
          )
        )
        wire_inserted_step_dependencies!(previous: @from_step, new_steps: new_steps, continuation: continuation)
        self.class.create_run_and_enqueue(new_steps.first, @workflow) unless paused_before_next_step?(new_steps.first)
      end
    end
  end

  def materialize_branch_steps!(branch_nodes, insertion_position)
    position = insertion_position
    branch_nodes.flat_map do |node|
      step_kinds = materialized_step_kinds_for(node)
      loop_id = %w[ loop retry_until ].include?(node["type"]) ? SecureRandom.uuid : nil

      step_kinds.map do |kind|
        details =
          case node["type"]
          when "try" then { "try_id" => node["id"] }
          when "step" then { BRANCH_PLAIN_STEP => true }
          else {}
          end
        step = Step.create!(
          workflow: @workflow,
          kind: kind,
          position: position,
          iteration: 1,
          loop_id: loop_id,
          placement_policy: placement_policy_for(kind),
          details: details
        )
        position += 1
        step
      end
    end
  end

  def materialized_step_kinds_for(node)
    case node["type"]
    when "step"
      [ node.fetch("kind") ]
    when "loop"
      Array(node["steps"]).map(&:to_s)
    when "retry_until"
      if node.fetch("repair_first", true)
        Array(node["repair"]).map(&:to_s) + Array(node["check"]).map(&:to_s)
      else
        Array(node["check"]).map(&:to_s)
      end
    when "try"
      [ node.fetch("step") ]
    else
      raise ArgumentError, "unsupported workflow branch node: #{node.inspect}"
    end
  end

  def shift_steps_after_branch!(from_position:, by:)
    @workflow.steps.where("position >= ?", from_position).where.not(id: @from_step.id).update_all(
      [ "position = position + ?", by ]
    )
  end

  def workflow_template_nodes
    Array(@workflow.chain_template).flat_map { |node| flatten_template_node(node) }
  end

  def flatten_template_node(node)
    case node["type"]
    when "try"
      branch_nodes = node.fetch("on_failure", {}).values.flat_map { |nodes| Array(nodes) }
      [ node ] + branch_nodes.flat_map { |branch_node| flatten_template_node(branch_node) }
    when "retry_until"
      branch_nodes = node.fetch("on_failure", {}).values.flat_map { |nodes| Array(nodes) }
      [ node ] + branch_nodes.flat_map { |branch_node| flatten_template_node(branch_node) }
    else
      [ node ]
    end
  end

  def enqueue_next_loop_iteration!(loop_node)
    # Ancestry first, top down (NY40): the new Steps' Runs roll up to the
    # WorkUnit, intent and Job.
    Workflow.transaction do
      Lineage.lock!(@workflow)
      @workflow.reload(lock: true)
      current_grade = @from_step.reload(lock: true)
      next if next_loop_iteration_already_materialized?(current_grade)

      continuation = current_grade.next_step
      insertion_position = current_grade.position + 1
      next_iteration = current_grade.iteration + 1
      loop_steps = loop_step_kinds(loop_node)
      loop_steps = loop_steps.first(loop_steps.size - 1) if final_review_iteration?(loop_node, next_iteration)
      loop_steps = Workflows::ReviewGateRegistry.continuation_steps(
        loop_steps: loop_steps,
        snapshotted_step_kinds: Array(@workflow.artifact("review_gate_contributions")).pluck("step_kind"),
        job: @workflow.job,
        trigger_kind: @workflow.trigger_kind
      )
      if skip_repair_for_transient_grader_failure?(current_grade, loop_node)
        loop_steps = Array(loop_node["check"]).map(&:to_s)
        record_transient_grader_repair_skip!(current_grade)
      end

      Step.transaction do
        loop_step_count = loop_steps.size
        @workflow.steps.where("position >= ?", insertion_position).update_all(
          [ "position = position + ?", loop_step_count ]
        )

        previous = current_grade
        new_steps = loop_steps.map.with_index do |kind, index|
          Step.create!(
            workflow: @workflow,
            kind: kind,
            position: insertion_position + index,
            iteration: next_iteration,
            loop_id: current_grade.loop_id,
            placement_policy: placement_policy_for(kind)
          )
        end

        ([ previous ] + new_steps).each_cons(2) { |step, next_step| step.update!(next_step_id: next_step.id) }
        new_steps.last.update!(next_step_id: continuation&.id)
        wire_inserted_step_dependencies!(previous: previous, new_steps: new_steps, continuation: continuation)

        unless paused_before_next_step?(new_steps.first)
          self.class.create_run_and_enqueue(new_steps.first, @workflow, parent_session_id: prior_iteration_session_id)
        end
      end
    end
  end

  # Steps::GraderCollect already knows -- from each failing required
  # grader's own persisted RunFailureClassification -- when every one of
  # them failed for a transient/infrastructure reason (worker_died, a full
  # disk, a DB lock timeout) rather than a code defect
  # (Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY). Materializing
  # a repair agent step (e.g. landing_fix) in that case just spends an agent
  # turn confirming what grader_collect already determined for free -- and
  # when the repair agent legitimately finds nothing to fix, it has no diff
  # to commit, which used to hard-fail the whole landing attempt (see
  # Steps::Base#no_changes_confirmed_not_broken?). Skip straight to another
  # check-only iteration instead. Still bounded by loop_max_iterations, so a
  # genuinely wedged infra outage still surfaces as a hard failure eventually.
  def skip_repair_for_transient_grader_failure?(step, loop_node)
    return false unless loop_node["type"] == "retry_until"
    return false unless step.kind == "grader_collect"

    step.details.to_h[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY] == true
  end

  def record_transient_grader_repair_skip!(step)
    log_message = "[step_dispatcher] skipping repair for iteration #{step.iteration} -- " \
                  "every failing required grader was classified transient/infrastructure; regrading instead"
    Rails.logger.info(log_message)
    @workflow.set_artifact!(
      "transient_grader_repair_skips",
      Array(@workflow.artifact("transient_grader_repair_skips")) + [ {
        "iteration" => step.iteration,
        "skipped_at" => Time.current.iso8601
      } ]
    )
  end

  def self.landing_queue_pause_deferred?(step, workflow)
    return false unless landing_queue_paused?(workflow)
    return false if landing_workflow_continuation_step?(step, workflow)

    record_landing_queue_pause!(workflow, step: step)
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, step.id, wait: START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
    true
  end

  def self.landing_workflow_continuation_step?(step, workflow)
    return false unless workflow.landing_workflow?
    return false unless workflow.running?

    step.previous_step.present? ||
      workflow.steps.where("position < ?", step.position).where(state: Step::TERMINAL_STATES).exists?
  end

  def paused_before_next_step?(step)
    manually_paused_before_next_step?(step) || landing_queue_paused_before_next_step?(step)
  end

  def manually_paused_before_next_step?(step)
    return false unless self.class.manually_paused?(@workflow)

    self.class.record_manual_pause!(@workflow, step: step)
    true
  end

  def landing_queue_paused_before_next_step?(step)
    self.class.landing_queue_pause_deferred?(step, @workflow)
  end

  def placement_policy_for(kind)
    Step::Kind.fetch(kind).placement_policy_for(@workflow.job.repository)
  end

  def next_loop_iteration_already_materialized?(current_grade)
    next_step = current_grade.next_step
    next_step&.loop_id == current_grade.loop_id &&
      next_step.iteration == current_grade.iteration + 1
  end

  def wire_inserted_step_dependencies!(previous:, new_steps:, continuation:)
    self.class.wire_inserted_step_dependencies!(previous: previous, new_steps: new_steps, continuation: continuation)
  end

  # Template steps carry an explicit depends_on edge to their template
  # predecessor, and the distributed ready set trusts that edge. Every runtime
  # insertion between a step and its continuation must therefore move the
  # continuation's edge onto the last inserted step; re-pointing next_step
  # alone left the continuation "ready" while the inserted work still ran.
  def self.wire_inserted_step_dependencies!(previous:, new_steps:, continuation:)
    return if new_steps.empty?

    ([ previous ] + new_steps).each_cons(2) do |dependency, dependent|
      dependent.update!(depends_on_ids: [ dependency.id ])
    end

    return unless continuation

    ids = continuation.depends_on_step_ids
    if ids.empty?
      continuation.update!(depends_on_ids: [ new_steps.last.id ])
    elsif ids.include?(previous.id)
      continuation.update!(depends_on_ids: ids.map { |id| id == previous.id ? new_steps.last.id : id })
    end
  end

  def exhaust_loop!(loop_node = nil)
    return enqueue_retry_until_failure_branch!(loop_node) if retry_until_failure_branch_available?(loop_node)

    cancel_post_loop_steps!(LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)
    @workflow.increment!(:failure_count)
    hard_fail_workflow!(LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)
  end

  def retry_until_failure_branch_available?(loop_node)
    return false unless loop_node&.fetch("type", nil) == "retry_until"
    return false if @from_step.details.to_h["retry_until_failure_branch_expanded"]

    retry_until_failure_branch_nodes(loop_node).present?
  end

  def enqueue_retry_until_failure_branch!(loop_node)
    branch_nodes = retry_until_failure_branch_nodes(loop_node)
    cancel_post_loop_steps!(LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)
    enqueue_try_failure_branch!(branch_nodes, LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)
    @from_step.update!(
      details: @from_step.details.to_h.merge(
        "retry_until_failure_branch_expanded" => true,
        "retry_until_failure_code" => LOOP_EXHAUSTED_AFTER_GRADER_FAILURE
      )
    )
  end

  def retry_until_failure_branch_nodes(loop_node)
    branch = Array(loop_node.dig("on_failure", LOOP_EXHAUSTED_AFTER_GRADER_FAILURE))
    return branch if branch.present?

    workflow_template_nodes
      .select { |node| node["type"] == "retry_until" }
      .detect do |node|
        Array(node["repair"]) == Array(loop_node["repair"]) &&
          Array(node["check"]) == Array(loop_node["check"]) &&
          Array(node.dig("on_failure", LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)).present?
      end
      &.dig("on_failure", LOOP_EXHAUSTED_AFTER_GRADER_FAILURE)
      .to_a
  end

  def cancel_post_loop_steps!(reason)
    Step.suppress_cancel_cascade do
      cursor = @from_step.next_step
      while cursor
        if cursor.may_cancel?
          cursor.cancellation_reason = reason
          cursor.cancel!
          cursor.save!
        end
        cursor = cursor.next_step
      end
    end
  end

  def hard_fail_workflow!(reason = nil)
    if reason
      @workflow.failure_reason = reason
      @workflow.artifacts = (@workflow.artifacts || {}).merge("failure_reason" => reason)
    end
    return unless @workflow.may_fail?

    # `reason` is a code this dispatcher chose, so it is the Problem; with no
    # reason the failed Step's Run explains the failure.
    evidence = @from_step ? { step_id: @from_step.id } : {}
    if reason
      @workflow.declare_problem_for_reason(reason, evidence: evidence)
    else
      @workflow.declare_problem(Problem.from_run(
        @from_step&.runs&.where(state: "failed")&.reorder(id: :desc)&.first, evidence: evidence
      ))
    end

    @workflow.fail!
    @workflow.save!
  end

  # The agent step being repaired is no longer reliably inside this loop at
  # this loop's own iteration: every review loop is review-first now, so
  # iteration 1's agent step is always a step *before* the loop (a bare
  # leading implement/respond, or the tail of a preceding loop), not one
  # sharing this loop's loop_id/iteration. Step#upstream_session_id already
  # solves this generally -- it walks back through previous_step ancestors,
  # skipping steps with no session, regardless of loop membership -- so
  # reuse it instead of re-deriving loop-relative lookup here.
  def prior_iteration_session_id
    @from_step.upstream_session_id
  end

  # Linear chain walk: starting at `@from_step.next_step`, find
  # the first step in `queued` state. Skips terminal gaps en route — the
  # chain can have skipped gaps when an upstream step proves future work
  # unnecessary (e.g. Steps::AutoRebase on a clean rebase). v3's graph version walks
  # edges instead of next_step pointers.
  # workflow-engine-v3 A5: a ready-set query rather than a walk.
  #
  # Ordering still comes from next_step_id -- that is what says which step is
  # *next* -- but whether it can run is now a question the graph answers:
  # every Step it depends on has settled. Fan-in falls out of that, which is
  # why WAITING_FOR_BATCH is gone: grader_collect simply is not ready while a
  # grader it depends on is still running.
  def find_next_runnable
    find_next_runnables.first
  end

  def find_next_runnables
    return distributed_ready_set if distributed_ready_set_enabled?

    # If we're advancing FROM a step, look at its successor (which
    # may be nil — that's "end of chain"). If we're not advancing
    # from anywhere (start_workflow case), look at the first step.
    cursor = @from_step ? @from_step.next_step : @workflow.first_step
    while cursor
      if cursor.state == "queued"
        if skippable_queued_step?(cursor)
          skip_queued_step!(cursor)
        elsif !ready?(cursor)
          return []
        else
          return [ cursor ]
        end
      end
      cursor = cursor.next_step
    end
    []
  end

  def distributed_ready_set
    first_serial_step = nil
    parallel_steps = []

    each_downstream_active_step do |step|
      # Serial steps share the mutable workspace and run in chain order. The
      # first active serial step is a barrier whether or not it is ready:
      # skipping past it once started a later review loop -- and then its
      # repair -- while an earlier loop was still reviewing and repairing.
      if step.running?
        next if parallel_runnable_step?(step)

        break
      end

      if skippable_queued_step?(step)
        skip_queued_step!(step)
        next
      end

      unless ready?(step)
        next if parallel_runnable_step?(step)

        break
      end

      if parallel_runnable_step?(step)
        parallel_steps << step
      else
        first_serial_step ||= step
        break
      end
    end

    parallel_steps.presence || Array(first_serial_step)
  end

  def each_downstream_active_step
    scope = @workflow.steps.order(:position, :id)
    scope = scope.where("position > ?", @from_step.position) if @from_step
    scope.each { |step| yield step if step.queued? || step.running? }
  end

  def distributed_ready_set_enabled?
    Feature.distributed_workflow_dag_enabled?(@workflow.job.repository)
  end

  def parallel_runnable_step?(step)
    step.placement_policy == Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT &&
      step.distributed_workflow_dag_enabled?
  end

  def downstream_work_pending?
    if distributed_ready_set_enabled?
      scope = @workflow.steps.active
      scope = scope.where("position > ?", @from_step.position) if @from_step
      return scope.exists?
    end

    cursor = @from_step ? @from_step.next_step : @workflow.first_step
    while cursor
      return true if cursor.queued? || cursor.running?

      cursor = cursor.next_step
    end
    false
  end

  def dispatch_parallel_inline_runs!(created_runs)
    return unless Thread.current[:syrus_current_run]&.workflow_id == @workflow.id

    created_runs.drop(1).reject(&:distributed_parallel_run?).each(&:reenqueue!)
  end

  def create_admitted_parallel_grader_runs(runnable_steps)
    GraderFanoutAdmission.synchronize(workflow: @workflow, steps: runnable_steps) do |decision|
      record_grader_fanout_admission!(decision, runnable_steps.size)
      if decision.steps.size < runnable_steps.size
        WorkflowPhaseAdmissionJob.enqueue_once(
          @workflow.id,
          wait: GraderFanoutAdmission::RECHECK_DELAY,
          priority: @workflow.solid_queue_priority
        )
      end
      decision.steps.filter_map do |step|
        create_run_or_defer_on_lock_conflict(step)
      end
    end
  end

  def parallel_grader_step?(step)
    step.kind.in?(%w[grader preflight_grader]) && parallel_runnable_step?(step)
  end

  def record_grader_fanout_admission!(decision, ready_count)
    previous = @workflow.artifact("grader_fanout_admission").to_h
    deferred = decision.steps.size < ready_count
    deferred_at = if deferred && decision.steps.any?
      Time.current.iso8601
    elsif deferred
      previous["deferred_at"] || Time.current.iso8601
    end
    entry = {
      "reason" => decision.reason,
      "ready_count" => ready_count,
      "released_count" => decision.steps.size,
      "available_slots" => decision.available_slots,
      "capacity" => decision.capacity,
      "active_runs" => decision.active_runs,
      "decided_at" => Time.current.iso8601,
      "deferred_at" => deferred_at
    }.compact
    current = @workflow.artifacts.to_h
    @workflow.update!(artifacts: current.merge(
      "grader_fanout_admission" => entry,
      "grader_fanout_admission_history" => (Array(current["grader_fanout_admission_history"]) + [ entry ]).last(50)
    ))
  end

  # Empty edges mean "just my predecessor", so a Step materialized before A5 --
  # or by a path that has not learned to write edges -- behaves exactly as it
  # did. `waits_for_terminal_step_kind` remains as the fallback for a fan-in
  # whose edges were never written.
  def ready?(step)
    return false if waiting_for_grader_batch?(step)
    return false if blocked_by_uncleared_retry_until_barrier?(step)
    return false unless Workflows::ImmutableReviewHeadBarrier.satisfied_for?(step)

    step.dependencies_settled?(settled_step: @from_step)
  rescue StandardError => e
    # Fail closed. Treating a failed check as "ready" started a merge train's
    # land step while its graders were still running; a Step left queued is
    # picked up again by the next dispatch or the reconciler.
    Rails.logger.warn("[StepDispatcher] readiness check failed for Step ##{step.id}: #{e.class}: #{e.message}")
    false
  end

  def skippable_queued_step?(step)
    artifact_key = Step::Kind.fetch(step.kind).skip_if_artifact
    artifact_key && @workflow.artifact(artifact_key).present?
  rescue ArgumentError
    false
  end

  def waiting_for_grader_batch?(step)
    grader_kind = Step::Kind.fetch(step.kind).waits_for_terminal_step_kind
    grader_kind.present? && grader_batch_for(step, grader_kind).any? { |grader| !grader.terminal? }
  rescue ArgumentError
    false
  end

  def blocked_by_uncleared_retry_until_barrier?(step)
    return false if step.loop_id.present?

    barrier_dependencies_for(step).any? do |dependency|
      next false unless retry_until_barrier_step?(dependency)

      latest = latest_retry_until_barrier_for(step, dependency.loop_id)
      # latest_retry_until_barrier_for ignores superseded barriers, so nil
      # means every barrier in the loop was retired -- a carried-forward
      # grade, a manual grade-loop restart. Nothing is left to clear, which
      # is the opposite of "wait forever": that reading left a merge train's
      # land step queued with no Run and no failure for two hours.
      next false if latest.nil?

      !latest.succeeded?
    end
  end

  def latest_retry_until_barrier_for(step, loop_id)
    Workflows::StepPreloader
      .sorted(@workflow.steps.where(loop_id: loop_id).where("position < ?", step.position), descending: true)
      .detect { |candidate| retry_until_barrier_step?(candidate) && !candidate.retry_until_barrier_superseded? }
  end

  def barrier_dependencies_for(step)
    if step.depends_on_step_ids.any?
      step.depends_on_steps
    else
      Array(step.previous_step)
    end
  end

  def retry_until_barrier_step?(dependency)
    dependency&.loop_id.present? &&
      Step::Kind.fetch(dependency.kind).fail_policy == :loop_iteration
  rescue ArgumentError
    false
  end

  def grader_batch_for(collect_step, grader_kind)
    scope = @workflow.steps.where(kind: grader_kind, iteration: collect_step.iteration)
    scope = scope.where(loop_id: collect_step.loop_id) if collect_step.loop_id.present?
    Workflows::StepPreloader.sorted(scope.where("position < ?", collect_step.position))
  end

  def skip_queued_step!(step)
    artifact_key = Step::Kind.fetch(step.kind).skip_if_artifact
    step.skip_with_reason!("#{artifact_key}_already_submitted")

    Rails.logger.info(
      "[StepDispatcher] workflow #{@workflow.id} skipped step #{step.id} " \
      "(#{step.kind}): #{artifact_key} already submitted"
    )
  end

  # Mergeability cached on the Job is now stale post-push (or a
  # PR just opened); badge says "needs rebase" until
  # PollAllMergeStatesJob's next tick. Schedule a focused
  # PollRebaseJob with a short delay so GitHub has time to
  # recompute, then the cache update broadcasts a refresh and the
  # show page morphs the badge live.
  MERGEABILITY_RECHECK_DELAY = 30.seconds

  def finish_workflow!
    return if workflow_finish_blocked_by_live_descendants?

    if @workflow.uncleared_retry_until_barrier?
      return hard_fail_workflow!("uncleared_retry_until_barrier_after_success")
    end

    if @workflow.pr_publication_missing_after_success?
      return hard_fail_workflow!("pr_publication_missing_after_success")
    end

    terminal_outcome = @workflow.terminal_descendant_outcome
    if terminal_outcome == :failed
      return fail_for_cancelled_tail! if @workflow.steps.cancelled.exists?

      return hard_fail_workflow!("terminal_descendant_failed_after_success")
    end

    return unless terminal_outcome == :succeeded

    return unless @workflow.may_succeed?

    @workflow.succeed!
    @workflow.save!
    StackRebaseCoordinator.parent_amended(@workflow.job) if pushed_workflow? && @workflow.trigger_kind != "stack_rebase"
    schedule_mergeability_recheck
    schedule_auto_merge_recheck
  end

  def finish_after_own_job_closure!
    @workflow.steps.where(state: "queued").find_each do |step|
      next if step.runs.active.exists?

      step.skip!
      step.save!
    end
    return nil if downstream_work_pending?

    finish_workflow!
    nil
  end

  def fail_for_cancelled_tail!
    cancelled_ids = @workflow.steps.cancelled.order(:position).pluck(:id)
    @workflow.set_artifact!("no_runnable_steps_after_cancellation", {
      "cancelled_step_ids" => cancelled_ids
    })
    hard_fail_workflow!("no_runnable_steps_after_cancellation")
  end

  def workflow_finish_blocked_by_live_descendants?
    return true if @workflow.runs.active.exists?
    return true if @workflow.projected_running_steps.any?

    downstream_work_pending?
  end

  def pushed_workflow?
    job = @workflow.job
    return false unless job.open? && job.pr_number.present?

    @workflow.steps.where(kind: %w[ pr_open push push_after_rebase force_push stack_force_push ]).where(state: "succeeded").exists?
  end

  def schedule_mergeability_recheck
    job = @workflow.job
    return unless job.pr_number.present? || job.external_pr_number.present?
    PollRebaseJob.set(wait: MERGEABILITY_RECHECK_DELAY).perform_later(job.id)
  end

  def schedule_auto_merge_recheck
    job = @workflow.job
    return unless pushed_workflow?
    return unless job.auto_merge_enabled?
    return unless job.pending_auto_merge?

    PollMergeStateJob.set(wait: MERGEABILITY_RECHECK_DELAY).perform_later(job.id)
  end
end
