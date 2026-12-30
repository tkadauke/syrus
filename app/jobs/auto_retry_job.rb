class AutoRetryJob < ApplicationJob
  queue_as :control_plane

  discard_on ActiveRecord::RecordNotFound
  # Transient database failures roll back the fenced transaction. Redeliver
  # the pending attempt, including when discovery failed before locking.
  retry_on ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionTimeoutError,
           ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked,
           wait: :polynomially_longer, attempts: 10

  def perform(auto_retry_attempt_id)
    attempt = AutoRetryAttempt.includes(:job, :workflow, run: :provider_session).find(auto_retry_attempt_id)
    return if attempt.performed_at.present? || attempt.skipped_reason.present?

    with_pending_attempt(attempt) { perform_unfenced(attempt) }
  rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionTimeoutError,
         ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked
    raise
  rescue StandardError => e
    if attempt
      with_pending_attempt(attempt) do
        attempt.update!(skipped_reason: "auto-retry execution failed: #{e.class}: #{e.message}".truncate(1_000))
        WorkUnits::AutoRetryBackoff.clear!(attempt)
      end
    end
    raise
  end

  def with_pending_attempt(attempt)
    BreakGlass::Fence.synchronize([ attempt.job_id ], workflow: attempt.workflow) do |active|
      attempt.reload(lock: true)
      next if attempt.performed_at.present? || attempt.skipped_reason.present?

      if active
        retry_after = Time.current + MANUAL_PAUSE_RETRY_DELAY
        attempt.update!(scheduled_at: retry_after)
        attempt.enqueue_retry_job!(wait_until: retry_after)
      else
        yield
      end
    end
  end

  def perform_unfenced(attempt)
    if attempt.workflow && ManualAgenticRun.requires_fresh_confirmation?(attempt.workflow)
      attempt.skip!(I18n.t("repairs.availability.fresh_confirmation_required"), reason_code: "fresh_confirmation_required")
      WorkUnits::AutoRetryBackoff.clear!(attempt)
      return
    end

    if (skip = attempt.stale_pending_skip)
      attempt.skip_stale_pending!(skip.reason, reason_code: attempt.stale_pending_reason_code, disposition: skip.disposition)
      log(attempt, "auto-retry skipped: #{skip.reason}")
      return
    end

    if stale_attempt?(attempt)
      attempt.skip!(stale_attempt_reason(attempt), reason_code: "source_workflow_superseded", disposition: AutoRetryAttempt::WAIT_DISPOSITION)
      WorkUnits::AutoRetryBackoff.clear!(attempt)
      log(attempt, "auto-retry skipped: #{attempt.skipped_reason}")
      return
    end

    return if skip_if_default_provider_changed(attempt)
    return if reschedule_if_provider_delay_not_due(attempt)
    return if skip_if_provider_delay_no_longer_matches(attempt)
    return if skip_if_failure_no_longer_retryable(attempt)
    return if reschedule_if_provider_blocked(attempt)
    return if reschedule_if_probe_failing(attempt)
    return if reschedule_if_failed_worker_host_still_critical(attempt)
    return if reschedule_if_active_work_owns_failed_step_retry(attempt)
    return if reschedule_if_manually_paused(attempt)

    result = perform_retry(attempt)

    if result.success?
      attempt.update!(performed_at: Time.current)
      WorkUnits::AutoRetryBackoff.clear!(attempt, terminal_state: nil)
      log(attempt, "auto-retry started via #{attempt.retry_kind}")
    elsif retry_result_circuit(result)&.open?
      reschedule_for_circuit(attempt, retry_result_circuit(result))
    elsif retry_result_active_work_lock?(result)
      reschedule_for_active_work_lock_result(attempt, result)
    else
      attempt.skip!(
        result.error.presence || "retry could not be started",
        reason_code: (result.reason_code if result.respond_to?(:reason_code))
      )
      WorkUnits::AutoRetryBackoff.clear!(attempt)
      log(attempt, "auto-retry skipped: #{attempt.skipped_reason}")
    end
  rescue WorkUnits::Launcher::LockConflict => e
    reschedule_for_active_work_unit(attempt, e)
  end

  private :perform_unfenced, :with_pending_attempt

  LADDER_MODES = {
    "retry_from_source" => :execute_recovery_mode,
    "rerun_graders" => :execute_recovery_mode,
    "switch_provider" => :retry_on_alternate,
    "switch_provider_step" => :retry_ladder_step,
    "deploy_fix" => :retry_ladder_step,
    "rebuild_train" => :rebuild_train,
    "fresh_session" => :retry_fresh_session
  }.freeze

  RETRY_DISPATCH = {
    "failed_step"           => :retry_failed_step,
    "resume_failed_step"    => :resume_failed_step,
    "retry_workflow"        => :retry_workflow,
    "preserved_merge_train" => :relaunch_preserved_merge_train
  }.freeze

  def self.dispatch_action(plan:, retry_kind:, fresh_workflow_required:)
    return nil if plan.operator_review_step?
    return LADDER_MODES.fetch(retry_kind) if LADDER_MODES.key?(retry_kind)
    return RETRY_DISPATCH.fetch(retry_kind, :retry_workflow) if retry_kind == AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND
    return nil if plan.declaration && !plan.automatic?
    return :retry_workflow if fresh_workflow_required
    return RETRY_DISPATCH.fetch(retry_kind, :retry_workflow) unless plan.declared?
    return :retry_workflow if plan.recommended_action == "fresh_implementation"
    return RETRY_DISPATCH.fetch(retry_kind, :retry_workflow) if plan.recommended_action == "wait"
    return :resume_failed_step if plan.recommended_action == "resume"
    return :retry_failed_step if plan.mode == "failed_step"

    nil
  end
  ACTIVE_WORK_UNIT_RETRY_DELAY = 5.minutes
  FAILED_WORKER_RETRY_DELAY = 5.minutes

  private

  # A manual pause holds the Job's work; an automatic retry is work. Running it
  # anyway either started a Run on a paused Job or, where the pause stopped the
  # replacement from being queued, skipped the attempt for good, so nothing
  # retried once the Job was unpaused. Wait the pause out instead, as for an
  # open provider circuit.
  MANUAL_PAUSE_RETRY_DELAY = 5.minutes

  def reschedule_if_manually_paused(attempt)
    workflow = attempt.workflow
    return false unless workflow && StepDispatcher.manually_paused?(workflow)

    retry_after = Time.current + MANUAL_PAUSE_RETRY_DELAY
    attempt.update!(scheduled_at: retry_after)
    attempt.enqueue_retry_job!(wait_until: retry_after)
    log(attempt, "auto-retry waits while the Job is paused; next check #{retry_after.iso8601}")
    true
  end

  # The attempt's failure depends on something outside the Job (the network, the
  # GitHub API, the database). While that dependency's typed probe fails, the
  # same attempt waits for it: no attempt is created or skipped, so the wait
  # neither advances the ladder nor gives a rung back (ProbeWait). The wait is
  # bounded; when it expires the attempt runs.
  def reschedule_if_probe_failing(attempt)
    probe = Probes.for_problem(attempt.failure_classification)
    return false unless probe

    now = Time.current
    started_at = attempt.probe_wait_started_at || now
    result = probe.call(**probe_context(attempt))
    decision = ProbeWait.decide(result: result, started_at: started_at, now: now)
    return false unless decision.hold?

    attempt.update!(probe_wait: probe.probe_name.to_s, probe_wait_started_at: started_at, scheduled_at: decision.retry_at)
    attempt.enqueue_retry_job!(wait_until: decision.retry_at)
    log(attempt, "auto-retry waits on probe #{probe.probe_name} (#{result.status}#{" #{result.code}" if result.code}); next check #{decision.retry_at.iso8601}")
    true
  end

  def probe_context(attempt)
    job = attempt.job
    {
      repository: job&.repository,
      user: job&.user,
      provider: attempt.agent_provider,
      workflow: attempt.workflow
    }
  end

  def reschedule_if_provider_blocked(attempt)
    return false if circuit_check_deferred_to_failover?(attempt)

    circuit = provider_circuit(attempt)
    return false unless circuit.open?

    reschedule_for_circuit(attempt, circuit)
    true
  end

  # A fresh-workflow retry skips the circuit check because routing can fail it
  # over to another provider.
  def circuit_check_deferred_to_failover?(attempt)
    attempt.retry_kind == "retry_workflow" && provider_failover_candidate?(attempt)
  end

  def provider_circuit(attempt)
    if attempt.retry_kind == "switch_provider_step"
      choice = Repairs::AgentRetry.new(attempt.run.step).automatic_switch(attempt.run)
      account = choice.account if choice&.provider == attempt.agent_provider
    elsif attempt.workflow.agent_provider == attempt.agent_provider
      account = attempt.workflow.provider_account
    end
    account ||= attempt.job&.user&.default_provider_account(attempt.agent_provider)
    ProviderCircuitBreaker.call(
      attempt.agent_provider,
      include_logs: false,
      user: attempt.job&.user,
      provider_account: account
    )
  end

  # The recovery plan can run that retry in place instead, on the attempt's
  # own provider, where no failover happens. Check the circuit it skipped.
  def in_place_circuit_still_open(attempt)
    return unless circuit_check_deferred_to_failover?(attempt)

    circuit = provider_circuit(attempt)
    circuit if circuit.open?
  end

  InPlaceCircuitOpen = Data.define(:circuit) do
    def success? = false
    def error = "provider circuit is open"
  end

  def provider_failover_candidate?(attempt)
    job = attempt.job
    return false unless job
    return false unless ProviderRouting::Resolver.rule_configured?(job: job, task_key: "retry")

    ProviderRouting::Resolver.call(job: job, task_key: "retry").any? do |candidate|
      candidate.provider != attempt.agent_provider
    end
  end

  PROVIDER_DELAYED_CLASSIFICATIONS = [ "rate_limited", ProviderUsageLimit::CLASSIFICATION ].freeze
  # Non-retryable classifications whose reconciler repair *is* a retry: a PR
  # branch that moved before pr_open pushed is repaired by retrying from the
  # current branch (WorkEngine::RepairPlanner::BranchDivergedPrOpen). The
  # retryability recheck below skipped every such attempt, so the repair was
  # scheduled, skipped, and the Job sat failed for a human.
  REPAIRED_BY_RETRY_CLASSIFICATIONS = %w[branch_diverged].freeze

  # The retryability recheck's verdict on its own: given the attempt as it was
  # scheduled and a fresh classification of its Run, does the recheck skip the
  # retry? Pure, so the failure-corpus replay (lib/failure_corpus) can ask it
  # for every recorded production attempt without running the job.
  def self.retryability_recheck_skips?(retry_kind:, failure_classification:, fresh:)
    return fresh.classification != failure_classification if LADDER_MODES.include?(retry_kind)
    return false if retry_kind == AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND
    return false if fresh.retryable
    return false if PROVIDER_DELAYED_CLASSIFICATIONS.include?(fresh.classification)
    return false if REPAIRED_BY_RETRY_CLASSIFICATIONS.include?(fresh.classification) &&
      fresh.classification == failure_classification

    true
  end

  def skip_if_provider_delay_no_longer_matches(attempt)
    return false unless PROVIDER_DELAYED_CLASSIFICATIONS.include?(attempt.failure_classification)
    return false unless attempt.run
    return false if trusted_provider_delay_attempt?(attempt)

    fresh = RunFailureClassifier.persist!(attempt.run)
    return false if fresh.classification == attempt.failure_classification

    attempt.skip!(
      "failure classification changed from #{attempt.failure_classification} to #{fresh.classification} before retry",
      reason_code: "failure_classification_changed", disposition: AutoRetryAttempt::WAIT_DISPOSITION
    )
    WorkUnits::AutoRetryBackoff.clear!(attempt)
    log(attempt, "auto-retry skipped: #{attempt.skipped_reason}")
    WorkEngine::Reconciler.request(source: self.class.name, job: attempt.job)
    true
  rescue StandardError => e
    Rails.logger.warn("[AutoRetryJob] failed to refresh Run ##{attempt.run_id} failure classification: #{e.class}: #{e.message}")
    false
  end

  def reschedule_if_provider_delay_not_due(attempt)
    return false unless PROVIDER_DELAYED_CLASSIFICATIONS.include?(attempt.failure_classification)
    return false unless attempt.scheduled_at&.future?

    attempt.enqueue_retry_job!(wait_until: attempt.scheduled_at)
    log(attempt, "auto-retry remains delayed until #{attempt.scheduled_at.iso8601}")
    true
  end

  # This fires whenever the fresh classification is non-retryable, which is not
  # the same thing as "it changed" -- and when the failure was never retryable
  # it fires on every attempt, forever. It used to report a change that had not
  # happened ("changed from worker_died_under_resource_pressure to
  # worker_died_under_resource_pressure"), write a budget-exempt reason, clear
  # the backoff, and ask the reconciler to look again -- which planned another
  # retry immediately, because a budget-exempt skip leaves attempt_number at 1.
  # Runs 121870/121914 spun ~460,000 attempts at two per second that way.
  #
  # So: say what actually happened, charge the budget for it, and do not poke
  # the reconciler. Re-requesting is what a genuine *transition* deserves (see
  # skip_if_provider_delay_no_longer_matches); a permanent verdict should still
  # clear any same-attempt backoff so WorkUnit projection does not stay blocked
  # after the retry has been skipped.
  def skip_if_failure_no_longer_retryable(attempt)
    return false unless attempt.run
    # A preserved merge train is scheduled *because* its failure is not the
    # member's fault, and the failures that qualify -- a lost landing lock, a
    # base that moved, no capable worker -- are all classified non-retryable.
    # Retryability was already the wrong proxy for "safe to reuse this
    # assembly" in MergeTrainFailureHandler#preservable_failure?; skipping here
    # would strand the very trains that decision kept alive. The ladder's
    # attempt budget, not retryability, is what bounds these.
    return false if attempt.retry_kind == AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND

    fresh = RunFailureClassifier.persist!(attempt.run)
    return false unless self.class.retryability_recheck_skips?(
      retry_kind: attempt.retry_kind,
      failure_classification: attempt.failure_classification,
      fresh: fresh
    )

    attempt.skip!(not_retryable_skip_reason(attempt, fresh), reason_code: "not_retryable")
    WorkUnits::AutoRetryBackoff.clear!(attempt)
    log(attempt, "auto-retry skipped: #{attempt.skipped_reason}")
    true
  rescue StandardError => e
    Rails.logger.warn("[AutoRetryJob] failed to refresh Run ##{attempt.run_id} failure classification: #{e.class}: #{e.message}")
    false
  end

  def not_retryable_skip_reason(attempt, fresh)
    reason = "#{AutoRetryAttempt::NOT_RETRYABLE_SKIP_PREFIX}: #{fresh.classification}"
    return reason if fresh.classification == attempt.failure_classification

    "#{reason} (was #{attempt.failure_classification})"
  end

  def skip_if_default_provider_changed(attempt)
    return false if attempt.retry_kind.in?(%w[switch_provider switch_provider_step])
    return false unless attempt.failure_classification == ProviderUsageLimit::CLASSIFICATION
    return false unless attempt.job&.job_provider_setting_default?

    desired_provider = attempt.job.workflow_agent_provider.presence
    return false if desired_provider.blank? || desired_provider == attempt.agent_provider

    attempt.skip_stale_pending!(
      "default provider changed from #{attempt.agent_provider} to #{desired_provider}; reconciler will retry with #{desired_provider}",
      reason_code: "default_provider_changed",
      disposition: AutoRetryAttempt::WAIT_DISPOSITION
    )
    log(attempt, "auto-retry skipped: #{attempt.skipped_reason}")
    WorkEngine::Reconciler.request(source: self.class.name, job: attempt.job)
    true
  end

  def trusted_provider_delay_attempt?(attempt)
    case attempt.failure_classification
    when "rate_limited"
      attempt.run.user&.gh_rate_limit_reset_at&.future?
    when ProviderUsageLimit::CLASSIFICATION
      ProviderQuotaReset.retry_after_for_run(attempt.run).present?
    else
      false
    end
  end

  def reschedule_for_circuit(attempt, circuit)
    retry_after = circuit.retry_after
    retry_after = Time.current + ProviderCircuitBreaker::OPEN_FOR unless retry_after && retry_after > Time.current

    attempt.update!(scheduled_at: retry_after)
    WorkUnits::AutoRetryBackoff.record!(attempt)
    attempt.enqueue_retry_job!(wait_until: retry_after)
    log(attempt, "auto-retry delayed until #{retry_after.iso8601}: #{circuit.reason}")
  end

  def reschedule_if_failed_worker_host_still_critical(attempt)
    return false unless attempt.failure_classification == AutoRetryAttempt::WORKER_DIED_CLASSIFICATION

    failed_host = attempt.workflow&.worker_hostname.presence
    return false unless failed_host

    sample = latest_failed_worker_sample(failed_host)
    return false unless sample

    health = WorkerHealthSampleAnalysis.health_for(sample).stringify_keys
    return false unless health["level"] == "critical"

    retry_after = Time.current + FAILED_WORKER_RETRY_DELAY
    context = {
      "reason" => "failed_worker_host_still_critical",
      "failed_worker_hostname" => failed_host,
      "sample_observed_at" => sample.observed_at.iso8601,
      "sample_health" => health,
      "retry_kind" => attempt.retry_kind,
      "workflow_id" => attempt.workflow_id,
      "run_id" => attempt.run_id,
      "checked_at" => Time.current.iso8601,
      "retry_at" => retry_after.iso8601
    }

    attempt.update!(
      scheduled_at: retry_after,
      failed_worker_hostname: failed_host,
      failed_worker_health_level: health["level"],
      failed_worker_health_reasons: health["reasons"],
      failed_worker_sample_observed_at: sample.observed_at,
      failed_worker_retry_deferred_until: retry_after,
      failed_worker_retry_context: context
    )
    WorkUnits::AutoRetryBackoff.record!(attempt)
    attempt.enqueue_retry_job!(wait_until: retry_after)
    log(attempt, "auto-retry delayed until #{retry_after.iso8601}: failed worker host #{failed_host} is still critical")
    true
  end

  def latest_failed_worker_sample(hostname)
    WorkerHostHealthSample
      .worker_role
      .where(hostname: hostname)
      .where("observed_at >= ?", Time.current - RunHostAdmission::HOST_SAMPLE_WINDOW)
      .order(observed_at: :desc)
      .first
  end

  def reschedule_for_active_work_unit(attempt, conflict)
    retry_after = Time.current + ACTIVE_WORK_UNIT_RETRY_DELAY

    attempt.update!(scheduled_at: retry_after)
    attempt.enqueue_retry_job!(wait_until: retry_after)
    log(
      attempt,
      "auto-retry delayed until #{retry_after.iso8601}: " \
        "active WorkUnit ##{conflict.work_unit.id} owns #{conflict.lock_key}"
    )
  end

  def reschedule_if_active_work_owns_failed_step_retry(attempt)
    return false unless WorkUnits::AutoRetryBackoff.same_attempt?(attempt.retry_kind) ||
      attempt.retry_kind == AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND
    return false unless attempt.job

    owner = WorkUnits::Ownership.active_unit_for_lock_key("job:#{attempt.job_id}")
    return false unless owner
    return false if owner.workflow_id.present? && owner.workflow_id == attempt.workflow_id

    retry_after = Time.current + ACTIVE_WORK_UNIT_RETRY_DELAY
    attempt.update!(scheduled_at: retry_after)
    attempt.enqueue_retry_job!(wait_until: retry_after)
    log(
      attempt,
      "auto-retry delayed until #{retry_after.iso8601}: " \
        "active WorkUnit ##{owner.id} owns job:#{attempt.job_id}"
    )
    true
  end

  def execute_recovery_mode(attempt)
    mode = RetryJobs::Mode.for(attempt.retry_kind).new(job: attempt.job, source_workflow_id: attempt.workflow_id)
    record_automatic_intervention(attempt, mode.recovery_action) { |plan| mode.execute(plan:) }
  end

  def retry_ladder_step(attempt)
    record_automatic_intervention(attempt, attempt.retry_kind) do
      RetryFailedStepEnqueuer.call(workflow: attempt.workflow, failed_step: attempt.run.step,
        ladder_attempt: attempt, agent_provider: attempt.agent_provider, disable_session_resume: true, restart_grade_loop: false)
    end
  end

  def retry_on_alternate(attempt)
    return unavailable_repair if attempt.workflow.provider_routing_holds.active.exists?
    return unavailable_repair unless attempt.agent_provider == WorkEngine::RelaunchCircuit.alternate_provider(attempt.run)

    retry_workflow(attempt)
  end

  def rebuild_train(attempt)
    workflow = attempt.workflow
    return unavailable_repair unless workflow.failed? && workflow.latest_for_job? && workflow.trigger_kind == "merge_train"
    return unavailable_repair unless Remediation::Resolver.call(step: attempt.run.step, workflow:).rebuild_unit?

    record_automatic_intervention(attempt, "rebuild_train") do
      RetryFailedStepEnqueuer.call(workflow:, restart_grade_loop: false, rebuild_unit: true)
    end
  end

  def retry_fresh_session(attempt)
    return unavailable_repair unless @gated_plan.automatic? && attempt.workflow.retry_available?

    clear_retry_worker_affinity!(attempt)
    record_automatic_intervention(attempt, "retry_fresh_session") do |plan|
      RetryFailedStepEnqueuer.call(workflow: attempt.workflow, failed_step: plan.step,
        agent_provider: attempt.agent_provider, disable_session_resume: true, restart_grade_loop: false)
    end
  end

  def unavailable_repair
    RetryFailedStepEnqueuer::Result.new(run: nil, workflow: nil, step: nil,
      error: "Repair is no longer available", reason_code: "repair_unavailable")
  end

  def perform_retry(attempt)
    plan = Recovery::Plan.for(attempt.workflow, step: attempt.run&.step, run: attempt.run)
    @gated_plan = plan
    # A preserved merge train relaunches its own failed step; a fresh workflow
    # for the anchor Job is never right (see below), and a Job in a train is
    # landing, which RetryWorkflowEligibility always refuses. Failures whose
    # Problem remediation is restart_workflow -- landing_validation_unproven
    # among them -- took that branch and the relaunch was skipped as "already
    # approved for landing", leaving the train to be torn down.
    action = self.class.dispatch_action(
      plan:,
      retry_kind: attempt.retry_kind,
      fresh_workflow_required: attempt.retry_kind != AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND &&
        fresh_workflow_required?(attempt)
    )
    unless action
      return RetryFailedStepEnqueuer::Result.new(
        workflow: nil, run: nil, step: nil,
        error: "recovery plan requires operator action"
      )
    end
    if runs_in_place_on_attempt_provider?(attempt, plan, action) && (circuit = in_place_circuit_still_open(attempt))
      return InPlaceCircuitOpen.new(circuit:)
    end
    if action == :retry_workflow && in_place_failed_step_retry?(attempt, plan)
      mode = RetryJobs::Modes::FailedStep.new(job: attempt.job, source_workflow_id: attempt.workflow_id)
      result = record_automatic_intervention(attempt, plan.recommended_action, mode: "failed_step") do |selected_plan|
        mode.execute(plan: selected_plan)
      end
      # The planner scheduled a fresh-workflow retry using its older safety
      # heuristics, but the authoritative recovery plan executed in place.
      # Record what actually ran and release the workflow's one fresh-retry
      # slot so a later Run failure can consume the next bounded attempt.
      attempt.update!(retry_kind: "failed_step") if result.success?
      return result
    end

    if action == :retry_failed_step
      result = retry_failed_step_from_plan(attempt, plan)
      attempt.update!(retry_kind: "failed_step") if result&.success? && attempt.retry_kind == "retry_workflow"
      return result
    end

    send(action, attempt)
  end

  # Whether the chosen action reruns the failed Step on the attempt's own
  # provider. retry_failed_step_from_plan starts a fresh Workflow when the
  # workspace is gone, and a content refusal moves to another provider.
  def runs_in_place_on_attempt_provider?(attempt, plan, action)
    return false if plan.problem_code == ProviderContentRefusal::CLASSIFICATION

    case action
    when :resume_failed_step then true
    when :retry_failed_step then running_in_place_step_retry?(attempt) || attempt.workflow.retry_available?
    when :retry_workflow then in_place_failed_step_retry?(attempt, plan)
    else false
    end
  end

  def in_place_failed_step_retry?(attempt, plan)
    !AutoRetryAttempt.outage_classification?(attempt.failure_classification) &&
      plan.mode == "failed_step" && plan.automatic? &&
      attempt.workflow.retry_available? && !fresh_workflow_required?(attempt) &&
      first_failed_run_for_step?(attempt.run)
  end

  def retry_failed_step_from_plan(attempt, plan)
    if running_in_place_step_retry?(attempt)
      return record_automatic_intervention(attempt, plan.recommended_action, mode: "failed_step") do
        retry_running_in_place_step(attempt)
      end
    end
    return retry_workflow(attempt) unless attempt.workflow.retry_available?

    clear_retry_worker_affinity!(attempt)
    provider = if plan.problem_code == ProviderContentRefusal::CLASSIFICATION
      alternate_provider_for(attempt)
    else
      attempt.agent_provider
    end
    if plan.problem_code == ProviderContentRefusal::CLASSIFICATION && provider.blank?
      return RetryFailedStepEnqueuer::Result.new(
        workflow: nil, run: nil, step: nil,
        error: "no other provider is available for content the provider refused"
      )
    end

    record_automatic_intervention(attempt, plan.recommended_action, mode: "failed_step") do |selected_plan|
      RetryFailedStepEnqueuer.call(
        workflow: attempt.workflow,
        agent_provider: provider,
        disable_session_resume: selected_plan.disable_session_resume?,
        restart_grade_loop: selected_plan.restart_grade_loop?,
        failed_step: selected_plan.step
      )
    end
  end

  def alternate_provider_for(attempt)
    refused = attempt.run&.agent_provider.presence || attempt.agent_provider
    ProviderRouting::Resolver.call(job: attempt.job, task_key: "retry").each do |candidate|
      provider = candidate.provider.to_s
      next if provider.blank? || provider == refused.to_s
      next if App::ProviderAvailability.for_user(attempt.job.user, provider)&.dig(:open) == true

      return provider
    end
    nil
  end

  def fresh_workflow_required?(attempt)
    recovery = attempt.workflow&.artifact("workspace_recovery_failure").to_h
    return true if recovery["classification"] == "workspace_recovery_failed"

    RetryFailedStepEnqueuer.fresh_workflow_required_for?(attempt.run&.step)
  end

  def first_failed_run_for_step?(run)
    run&.step&.runs&.where(state: "failed")&.one? == true
  end

  def provider_auth_failure?(attempt)
    attempt.failure_classification == ProviderAuthFailure::CLASSIFICATION
  end

  def retry_result_circuit(result)
    result.circuit if result.respond_to?(:circuit)
  end

  def retry_result_active_work_lock?(result)
    result.respond_to?(:active_work_lock?) && result.active_work_lock?
  end

  def reschedule_for_active_work_lock_result(attempt, result)
    retry_after = Time.current + ACTIVE_WORK_UNIT_RETRY_DELAY

    attempt.update!(scheduled_at: retry_after)
    attempt.enqueue_retry_job!(wait_until: retry_after)
    log(attempt, "auto-retry delayed until #{retry_after.iso8601}: #{result.error}")
  end

  def stale_attempt?(attempt)
    # A workflow that succeeded has nothing left to retry: whatever step this
    # attempt was raised for was already recovered or skipped on the way to
    # success.
    #
    # This has to be checked explicitly because
    # `superseded_by_successful_workflow?` only looks for a *later* successful
    # workflow, never at the source succeeding on its own. The reconciler's
    # CancelStaleAutoRetryWorkflow repair does treat that as superseded, so
    # the two disagreed: a retry whose own source then succeeded passed this
    # check, started, and was cancelled moments later -- and the cancellation
    # left a requested WorkIntent behind for the launcher to materialize
    # again. Three intents produced fourteen cancelled workflows that way.
    # Both sides now share one rule.
    Workflows::AutoRetrySupersession.superseded?(attempt.workflow)
  end

  def stale_attempt_reason(attempt)
    if (newer = Workflows::AutoRetrySupersession.later_job_attempt_for(attempt.workflow))
      return "source workflow was already superseded by newer attempt Workflow ##{newer.id} (#{newer.state})"
    end

    "source workflow was already superseded by a successful workflow"
  end

  def retry_failed_step(attempt)
    if running_in_place_step_retry?(attempt)
      return record_automatic_intervention(attempt, "rerun_check") { retry_running_in_place_step(attempt) }
    end

    if attempt.workflow.retry_available?
      clear_retry_worker_affinity!(attempt)
      record_automatic_intervention(attempt, "rerun_check") do
        RetryFailedStepEnqueuer.call(
          workflow: attempt.workflow,
          agent_provider: attempt.agent_provider,
          disable_session_resume: attempt.failure_classification == "agent_resume_unavailable",
          restart_grade_loop: false,
          failed_step: attempt.run&.step
        )
      end
    else
      retry_workflow(attempt)
    end
  end

  # The relaunch MergeTrainFailureHandler promised when it kept the assembled
  # train alive. It resumes the preserved workflow in place -- the integration
  # branch, the already-graded tree and the member rows all stay as they were
  # -- rather than asking the dispatcher for a replacement train, which would
  # refuse while this train is still active.
  #
  # Every exit that is not a started run tears the train down for its real
  # failure reason. An active train with nothing driving it is the exact state
  # that used to be reaped two minutes later as "no active Workflow or WorkUnit
  # owns it", burying the cause; preservation must never be able to produce it.
  def relaunch_preserved_merge_train(attempt)
    workflow = attempt.workflow
    train = merge_train_for(workflow)
    if train.nil? || train.terminal?
      return preserved_relaunch_result(attempt, "the merge train is no longer active")
    end
    if provider_auth_failure?(attempt)
      return tear_down_preserved_merge_train(attempt, "the provider that failed is pinned to this workflow")
    end
    unless workflow.retry_available?
      return tear_down_preserved_merge_train(attempt, RetryFailedStepEnqueuer::WORKSPACE_CLEANED_UP_MESSAGE)
    end

    result = start_preserved_merge_train_relaunch(attempt, workflow)
    return result if result.success?
    # A lock conflict or an open provider circuit is a "not yet", not a "no":
    # `perform` reschedules both, and the train keeps waiting for this attempt.
    return result if retry_result_active_work_lock?(result) || retry_result_circuit(result)&.open?

    tear_down_preserved_merge_train(attempt, result.error)
  end

  def start_preserved_merge_train_relaunch(attempt, workflow)
    session = preserved_merge_train_resume_session(attempt)
    return RetryFailedStepEnqueuer.call(
      workflow: workflow,
      agent_provider: attempt.agent_provider,
      restart_grade_loop: false,
      failed_step: attempt.run&.step
    ) unless session

    RetryFailedStepEnqueuer.call(
      workflow: workflow,
      parent_session_id: session.session_id,
      prompt: Prompts::Resume.new.to_s,
      agent_provider: session.provider.presence || attempt.agent_provider,
      restart_grade_loop: false
    )
  end

  # An agentic step inside a preserved train (a reconcile, a landing fix) is
  # worth resuming with its captured session, the same way `resume_failed_step`
  # would have. A non-agentic one -- assemble, land -- has no session and is
  # simply re-run.
  def preserved_merge_train_resume_session(attempt)
    return nil unless attempt.run&.step&.agentic?
    return nil if attempt.failure_classification == "agent_resume_unavailable"

    session = attempt.run.provider_session
    return nil unless session
    return nil if session.provider.present? && session.provider != attempt.agent_provider

    session
  end

  def tear_down_preserved_merge_train(attempt, reason)
    MergeTrainFailureHandler.call(workflow: attempt.workflow, allow_preservation: false)
    preserved_relaunch_result(
      attempt,
      "the preserved merge train could not be relaunched (#{reason.presence || 'unknown reason'}); the train was torn down"
    )
  end

  def preserved_relaunch_result(attempt, error)
    RetryFailedStepEnqueuer::Result.new(run: nil, workflow: attempt.workflow, step: attempt.run&.step, error: error)
  end

  def merge_train_for(workflow)
    id = workflow&.artifact("merge_train_id")
    id.present? ? MergeTrain.find_by(id: id) : nil
  end

  def running_in_place_step_retry?(attempt)
    step = attempt.run&.step
    return false unless step && Step::Kind.fetch(step.kind).deterministic_idempotent_repair?

    declaration = Step::Kind.recovery_handler_for(step.kind).recovery_for(attempt.failure_classification)
    !declaration.equal?(Steps::Base::UNDECLARED) && declaration.in_place? && step.running? && attempt.workflow&.running?
  end

  def retry_running_in_place_step(attempt)
    step = attempt.run.step
    clear_retry_worker_affinity!(attempt)
    replacement = StepDispatcher.create_run_and_enqueue(step, attempt.workflow)

    RetryFailedStepEnqueuer::Result.new(
      run: replacement,
      workflow: attempt.workflow,
      step: step,
      error: replacement ? nil : "replacement run could not be queued"
    )
  end

  def clear_retry_worker_affinity!(attempt)
    clear_failed_worker_affinity!(attempt) if attempt.failure_classification == AutoRetryAttempt::WORKER_DIED_CLASSIFICATION
    clear_unprovisioned_worker_affinity!(attempt) if attempt.failure_classification == AutoRetryAttempt::WORKER_ENVIRONMENT_MISSING_CLASSIFICATION
  end

  # A prepare that failed because its worker lacks a system dependency must
  # not be pinned back onto that worker. Prepare is the workflow's first step,
  # so nothing but a fresh checkout is left behind; the workspace is not lost,
  # only abandoned for one on a provisioned worker.
  def clear_unprovisioned_worker_affinity!(attempt)
    workflow = attempt.workflow
    return unless workflow
    return unless attempt.run&.step&.kind == "prepare"
    return unless workflow.worker_hostname.present? || workflow.worker_storage_key.present?

    WorkflowWorkspaceLifecycle.clear_routing_affinity!(
      workflow,
      actor: "auto_retry_job",
      reason: "worker is missing a system dependency prepare needs",
      storage_lost: false
    )
    workflow.reload
    attempt.run&.association(:step)&.reset
  end

  def clear_failed_worker_affinity!(attempt)
    workflow = attempt.workflow
    return unless workflow
    return unless workflow.worker_hostname.present? || workflow.worker_storage_key.present?

    WorkflowWorkspaceLifecycle.clear_routing_affinity!(
      workflow,
      actor: "auto_retry_job",
      reason: "owning worker died"
    )
    workflow.reload
    attempt.run&.association(:step)&.reset
  end

  def retry_workflow(attempt)
    record_automatic_intervention(attempt, "rerun_check") do
      RetryWorkflowEnqueuer.call(
        job: attempt.job,
        agent_provider: retry_agent_provider(attempt),
        artifacts: { "auto_retry_attempt_id" => attempt.id },
        provider_validation: :none,
        automatic: true
      )
    end
  end

  # Keeping the failed provider is right for almost every retry -- the work is
  # what failed, not the provider. A provider-auth failure inverts that: the
  # provider is the broken part, so leave it blank and let routing resolve it
  # again against the auth-error evidence this failure just wrote.
  def retry_agent_provider(attempt)
    return nil if provider_auth_failure?(attempt) && attempt.retry_kind != "switch_provider"

    attempt.agent_provider
  end

  def resume_failed_step(attempt)
    session = attempt.run&.provider_session
    return retry_workflow(attempt) unless session && attempt.workflow.retry_available? && attempt.run.step&.agentic?
    return retry_failed_step(attempt) if attempt.failure_classification == "agent_resume_unavailable"
    return retry_failed_step(attempt) if session.provider.present? && session.provider != attempt.agent_provider

    record_automatic_intervention(attempt, "resume") do
      RetryFailedStepEnqueuer.call(
        workflow: attempt.workflow,
        parent_session_id: session.session_id,
        prompt: Prompts::Resume.new.to_s,
        agent_provider: session.provider.presence || attempt.agent_provider,
        restart_grade_loop: false
      )
    end
  end

  def record_automatic_intervention(attempt, action, mode: attempt.retry_kind, &block)
    RecoveryInterventions::Perform.call(
      job: attempt.job, source_workflow: attempt.workflow, action:, mode:,
      actor_type: "system", origin: "auto_retry_job", reason: attempt.failure_classification,
      plan: @gated_plan,
      &block
    )
  end

  def log(attempt, message)
    run = attempt.job.runs.reorder(created_at: :desc).first
    return unless run

    JobLog.append!(run: run, chunk: message, kind: "system")
  rescue StandardError
    nil
  end
end
