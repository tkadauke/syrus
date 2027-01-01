class RetryFailedStepEnqueuer
  Error = Class.new(StandardError)

  WORKSPACE_FAILURES = %w[git_state_corrupt workspace_checkout_invalid workspace_lost workspace_recovery_failed].freeze
  WORKSPACE_CLEANED_UP_MESSAGE = "Workspace already cleaned up - use Start over.".freeze
  ACTIVE_WORK_LOCK_ERROR = "active_work_lock".freeze

  Blocker = Data.define(:reason_code, :workflow_id, :workflow_slug, :work_unit_id) do
    def message
      identity = workflow_slug.presence || ("WorkUnit ##{work_unit_id}" if work_unit_id)
      identity ? "Available after #{identity} finishes." : "Available after active work finishes."
    end

    def as_json(*)
      {
        reason_code: reason_code,
        workflow_id: workflow_id,
        workflow_slug: workflow_slug,
        work_unit_id: work_unit_id,
        message: message
      }.compact
    end
  end

  Result = Data.define(:run, :workflow, :step, :error, :reason_code) do
    def initialize(reason_code: nil, **attributes)
      super(reason_code: reason_code, **attributes)
    end

    def success? = run.present?
    def active_work_lock? = reason_code == ACTIVE_WORK_LOCK_ERROR
  end

  ResumeEligibility = Data.define(:step, :source_step, :remediation) do
    # Immutable graders read their own snapshot. Only the pinned workspace
    # consumes the retry pin before the step uses its checkout.
    def source_refusal
      return :remediation_requires_new_attempt unless remediation.resume_step?
      :source_requires_workspace unless step.placement_policy == Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
    end

    def eligible?
      remediation.resume_step? || remediation.rebuild_unit?
    end

    def message
      return if eligible?

      if remediation.restart_workflow?
        "Step '#{source_step.kind}' cannot be resumed in place; call retry_job with mode: implementation to start a new Workflow attempt."
      else
        "Step '#{source_step.kind}' cannot be resumed in place (remediation: #{remediation.action})."
      end
    end
  end

  def self.call(...) = new(...).call

  def self.preflight(workflow:) = new(workflow: workflow).active_work_blocker

  def self.resume_eligibility(workflow:, failed_step:)
    new(workflow: workflow, failed_step: failed_step).resume_eligibility
  end

  # Whether retrying this failed step can actually run. The Job page offers
  # Retry from this answer, so it must be the same check the retry itself
  # makes: offering a retry that resume_eligibility then refuses leaves the
  # operator with a button that only ever fails.
  def self.resumable?(workflow:, failed_step:, from_source: false)
    retry_refusal(workflow:, failed_step:, from_source:).nil?
  end

  def self.retry_refusal(workflow:, failed_step:, from_source: false)
    eligibility = new(workflow:, availability_operation: (:retry_from_source if from_source)).resume_eligibility(failed_step)
    return eligibility.source_refusal if from_source

    :remediation_requires_new_attempt unless eligibility.eligible?
  end

  def self.operator_resumable?(workflow, step)
    eligibility = resume_eligibility(workflow:, failed_step: step)
    return false unless eligibility.source_step == step && eligibility.step == step && step.failed?
    return false if grade_loop_failure?(step) || eligibility.remediation.rebuild_unit?
    return false if !eligibility.eligible? && !eligibility.remediation.source.in?(%i[step_declaration problem_default work_definition])

    WorkDefinitions.for(workflow.work_unit&.kind || workflow.trigger_kind).retry_policy.allows_recovery?(:resume_step, step)
  end

  def self.fresh_workflow_required_for?(step)
    classification = failure_evidence_run(step)&.run_failure_classification&.classification
    return false if classification.blank?

    Problem::Kind.resolve(classification)&.default_remediation == :restart_workflow
  end

  def self.failed_step_for(workflow)
    cancelled_loop = cancelled_grade_loop_restart_step_for(workflow)
    return cancelled_loop if cancelled_loop

    step = Workflows::StepPreloader.sorted(workflow.steps.where(state: "failed"), descending: true)
      .detect { |candidate| !candidate.retry_until_barrier_superseded? } ||
      unstarted_retry_step_for(workflow) ||
      cancelled_publication_step_for(workflow)
    step = recovery_target_for(step, target: :iteration) if grade_loop_failure?(step)
    return unless step
    return if crosses_uncleared_retry_until_barrier?(step)

    declared_recovery_target(step)
  end

  # The Run that speaks for the Step's failure: its latest Run, unless that
  # one is a retry cancelled before it started (see
  # unstarted_retry_behind_failure?), which judged nothing -- then the failed
  # Run before it.
  def self.failure_evidence_run(step)
    return unless step

    latest, previous = step.runs.reorder(id: :desc).limit(2).to_a
    unstarted_cancelled_retry?(latest) && previous&.failed? ? previous : latest
  end

  # A failed Workflow whose failing Step was reopened for a retry and then
  # failed in the same breath: the Workflow's failure cancelled the fresh Run
  # before it started and left the Step queued, so no Step reads as failed.
  # Workflow#cancel_orphan_active_runs! now puts such a Step back to failed;
  # this finds the ones already stored in that shape, so they resume from the
  # failed Step instead of offering only a restart from base.
  def self.unstarted_retry_step_for(workflow)
    return unless workflow&.failed?

    # Runs looked up by this Workflow's queued Step ids (runs.step_id is
    # indexed), never by state across the whole runs table: this runs on every
    # Job page load.
    queued_ids = workflow.steps.where(state: "queued").pluck(:id)
    return if queued_ids.empty?

    candidate_ids = Run.where(step_id: queued_ids, state: "cancelled", started_at: nil).distinct.pluck(:step_id)
    return if candidate_ids.empty?

    candidates = workflow.steps.where(id: candidate_ids)
    Workflows::StepPreloader.sorted(candidates, descending: true).detect do |candidate|
      unstarted_retry_behind_failure?(candidate) && !candidate.retry_until_barrier_superseded?
    end
  end

  def self.unstarted_retry_behind_failure?(step)
    return false unless step&.queued?

    latest, previous = step.runs.reorder(id: :desc).limit(2).to_a
    unstarted_cancelled_retry?(latest) && previous&.failed? == true
  end

  def self.unstarted_cancelled_retry?(run)
    run&.cancelled? == true && run.started_at.nil?
  end
  private_class_method :unstarted_cancelled_retry?

  def self.grade_loop_failure?(step)
    step&.loop_id.present? && Step::Kind.handler_for(step.kind).recovery_loop_family == :grade
  end

  def self.recovery_target_for(step, target:)
    Step::Kind.handler_for(step.kind).recovery_target_for(step, target: target)
  end

  def self.declared_recovery_target(step)
    run = failure_evidence_run(step)
    code = run&.run_failure_classification&.classification || step.details.to_h["failure_code"]
    declaration = Step::Kind.recovery_handler_for(step.kind).recovery_for(code)
    return step if declaration.equal?(Steps::Base::UNDECLARED)

    recovery_target_for(step, target: declaration.target)
  end

  def self.cancelled_grade_loop_restart_step_for(workflow)
    # Every query here filters Steps beyond workflow_id, so ORDER BY position
    # cannot use an index and MySQL would filesort whole rows; this runs on
    # every Job page load. Sort in Ruby (Workflows::StepPreloader.sorted).
    collectors = Workflows::StepPreloader.sorted(
      workflow.steps.where(kind: recovery_loop_kinds(Steps::GradeLoopMember, role: :collector)).where.not(loop_id: nil),
      descending: true
    )
    inspected_loop_ids = {}

    collectors.each do |collector|
      next if inspected_loop_ids[collector.loop_id]

      inspected_loop_ids[collector.loop_id] = true
      next if collector.retry_until_barrier_superseded?

      iteration_steps = Workflows::StepPreloader.sorted(
        workflow.steps.where(loop_id: collector.loop_id, iteration: collector.iteration)
      )
      next unless iteration_steps.any? { |candidate| candidate.runs.any? || candidate.failed? || candidate.succeeded? }

      cancelled_required = iteration_steps.any? do |candidate|
        candidate.cancelled? &&
          (Step::Kind.handler_for(candidate.kind).recovery_loop_role != :fanout_member ||
            candidate.details.to_h.fetch("required", true))
      end
      next unless cancelled_required

      fanout = recovery_target_for(collector, target: :iteration)
      return fanout if fanout
    end

    nil
  end
  private_class_method :grade_loop_failure?, :recovery_target_for, :declared_recovery_target,
    :cancelled_grade_loop_restart_step_for

  # grader_collect fails "due to infrastructure" (TRANSIENT_ONLY_FAILURE) when
  # every failing required grader failed for a transient reason. Re-running the
  # collect only re-reads those same failed graders and fails again at once;
  # the retry has to run the graders. Inside a retry-until loop the loop
  # regrades on its own (grade_loop_failure?), so this is for a plain collect.
  # Returns the highest failed grader; failed_grader_siblings and
  # reopen_collect_barrier_after_grader! take care of the rest.
  def self.infrastructure_failed_grader_for(step)
    return unless step&.kind == "grader_collect"
    return unless step.details.to_h[Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY] == true
    return if grade_loop_failure?(step)

    Workflows::StepPreloader.sorted(
      step.workflow.steps.where(kind: "grader", state: "failed", loop_id: step.loop_id, iteration: step.iteration),
      descending: true
    ).first
  end

  # A fanout batch can fail more than one required grader at once; retrying
  # only the single Step returned by failed_step_for left every sibling
  # sitting in state: "failed" with no new Run, so grader_collect immediately
  # re-failed on the untouched siblings the moment the retried grader
  # finished -- a dead-end retry. Every other "grader" Step sharing this
  # one's loop_id/iteration and still failed needs the same reopen + Run.
  def self.failed_grader_siblings(step)
    return [] unless recovery_loop_member?(step, Steps::GradeLoopMember, role: :fanout_member)

    Workflows::StepPreloader.sorted(
      step.workflow.steps
        .where(kind: recovery_loop_kinds(Steps::GradeLoopMember, role: :fanout_member), state: "failed",
          loop_id: step.loop_id, iteration: step.iteration)
        .where.not(id: step.id)
    )
  end

  def self.recovery_loop_kinds(family, role:)
    Step::Kind.entries.filter_map do |entry|
      handler = entry.handler_class
      entry.kind if handler.recovery_loop_family == family.recovery_loop_family && handler.recovery_loop_role == role
    end
  end

  def self.recovery_loop_member?(step, family, role:)
    return false unless step

    handler = Step::Kind.handler_for(step.kind)
    handler.recovery_loop_family == family.recovery_loop_family && handler.recovery_loop_role == role
  end

  def self.crosses_uncleared_retry_until_barrier?(step)
    return false if step.loop_id.present?

    latest_retry_until_barriers_before(step).any? { |barrier| !barrier.succeeded? }
  end

  def self.retry_until_barrier_step?(step)
    step.loop_id.present? &&
      Step::Kind.fetch(step.kind).fail_policy == :loop_iteration
  rescue ArgumentError
    false
  end

  def self.latest_retry_until_barriers_before(step)
    step.workflow.steps
        .where("position < ?", step.position)
        .reorder(position: :desc, id: :desc)
        .each_with_object({}) do |candidate, barriers|
          next unless retry_until_barrier_step?(candidate)

          barriers[candidate.loop_id] ||= candidate
        end
        .values
        .reject(&:retry_until_barrier_superseded?)
  end

  def self.cancelled_publication_step_for(workflow)
    return unless workflow&.failed?
    return unless workflow.failure_reason == "pr_publication_missing_after_success" ||
      workflow.artifact("failure_reason") == "pr_publication_missing_after_success"

    publication_kinds = workflow.work_definition.review_publication_step_kinds
    return if publication_kinds.empty?

    publication_step = workflow.steps
      .where(kind: publication_kinds)
      .reorder(:position, :id)
      .first
    return unless publication_step&.cancelled? && publication_step.runs.none?

    publication_step
  end

  def initialize(workflow:, parent_session_id: nil, prompt: nil, agent_provider: nil, disable_session_resume: false,
                 restart_grade_loop: true, failed_step: nil, rebuild_unit: false, availability_operation: nil, verified_batch: nil,
                 choice: nil, probe: nil, skip_override: nil, operator: nil, ladder_attempt: nil)
    @workflow = workflow
    @parent_session_id = parent_session_id
    @prompt = prompt
    @agent_provider = agent_provider.to_s.presence
    @disable_session_resume = disable_session_resume
    @restart_grade_loop = restart_grade_loop
    @failed_step = failed_step
    # The repair planner already decided this unit is rebuilt
    # (Remediation::Resolver#rebuild_unit?); the rebuild needs no retryable
    # failed Step, and the failed-step lookup may find none (only superseded
    # loop iterations failed).
    @rebuild_unit = rebuild_unit
    @operator = operator
    @ladder_attempt = ladder_attempt
    @choice = choice
    @probe = probe
    @skip_override = skip_override
    @verified_batch = verified_batch
    @availability_operation = availability_operation
  end

  def call
    Job.transaction do
      # Epic before Job (Syrus::LockOrder): rebuilding an Epic's merge train
      # dispatches it, and MergeTrainDispatcher locks the Epic, then members.
      merge_train_epic&.lock!
      # Then the Workflow's ancestry, top down (NY40): the retry writes the
      # failed Step, then reopens the Workflow. A merge-train rebuild also
      # locks the train's other Jobs, so they come first with this one.
      train = merge_train_for_lock_order
      Lineage.lock_all!([ *(train ? LandingRetrier.lock_targets_for(train) : []), workflow ])
      workflow.job.reload(lock: true)
      workflow.reload(lock: true)
      @failed_step = Step.find(failed_step.id) if failed_step
      if @ladder_attempt && !ladder_retry_available?
        next failure(I18n.t("repairs.choice_stale"), reason_code: "repair_unavailable")
      end

      call_with_locked_job
    end
  rescue WorkUnits::Launcher::LockConflict => e
    failure("#{ACTIVE_WORK_LOCK_ERROR}: active WorkUnit ##{e.work_unit.id} already owns #{e.lock_key}")
  end

  private

  attr_reader :workflow, :parent_session_id, :prompt, :agent_provider, :disable_session_resume,
    :restart_grade_loop, :failed_step

  def ladder_retry_available?
    attempt = @ladder_attempt
    return false unless workflow.retry_available? && failed_step && attempt.workflow_id == workflow.id
    failed_step.lock!
    return false unless failed_step.failed? && failed_step == self.class.failed_step_for(workflow)

    source = failed_step.runs.lock.reorder(created_at: :desc, id: :desc).first
    return false unless source&.failed? && source.id == attempt.run_id
    return false unless RunFailureClassification.lock.find_by(run: source)&.classification == attempt.failure_classification
    return false if workflow.provider_routing_holds.active.lock.exists?
    return false if workflow.job.runaway_protection.present?

    if attempt.retry_kind == "deploy_fix"
      return attempt.failure_classification == "syrus_defect" && WorkEngine::RelaunchCircuit.deploy_changed?(source)
    end

    return false unless attempt.retry_kind == "switch_provider_step"

    @selected = Repairs::AgentRetry.new(failed_step).automatic_switch(source)
    @selected && @selected.provider == attempt.agent_provider
  end

  def call_with_locked_job
    # Direct and automatic callers can bypass the interactive preflight.
    if ManualAgenticRun.requires_fresh_confirmation?(workflow)
      return failure(I18n.t("repairs.availability.fresh_confirmation_required"), reason_code: "fresh_confirmation_required")
    end

    if @choice || @skip_override
      checks = Repairs::Availability.new(workflow.job, workflow:)
      if @choice
        unless @operator && JobPolicy.new(@operator, workflow.job).manage_execution?
          return failure(I18n.t("repairs.choice_stale"))
        end
        @selected = checks.offered_choices.find { |option| option.identity == @choice }
        unless @selected && (@selected.operation != "recheck_external" || passed_probe?)
          return failure(I18n.t("repairs.choice_stale"))
        end
      else
        entry = checks.operator_retry(:override_gate)
        return failure(entry.message) unless entry.available?
      end
      @failed_step = self.class.failed_step_for(workflow)
      @disable_session_resume = true
    elsif @availability_operation
      checks = Repairs::Availability.new(workflow.job, workflow:)
      availability = checks.public_send(@availability_operation)
      return failure(availability.message, reason_code: availability.reason_code) unless availability.available?
      return rerun_graders!(checks.grader_rerun) if @availability_operation == :rerun_graders
    end

    return failure("Workflow is not in a failed state.") unless workflow.failed?
    return failure(WORKSPACE_CLEANED_UP_MESSAGE) unless workflow.retry_available? || from_source?
    return rebuild_merge_train if @rebuild_unit && workflow.trigger_kind == "merge_train"

    failed_step = targeted_failed_step || self.class.failed_step_for(workflow)
    return failure("No failed step to retry.") unless failed_step
    eligibility = resume_eligibility(failed_step)
    if from_source? && (reason = eligibility.source_refusal)
      return failure(I18n.t("repairs.availability.#{reason}"), reason_code: reason.to_s)
    end
    failed_step = eligibility.step
    recovery_source_step = eligibility.source_step
    recovery_branch = if recovery_source_step != failed_step
      recovery_branch_for(failed_step, through: recovery_source_step)
    else
      [ failed_step ]
    end
    return rebuild_merge_train if terminal_merge_train_rebuild_required?

    remediation = eligibility.remediation
    return rebuild_merge_train if remediation.rebuild_unit?
    return failure(eligibility.message) unless eligibility.eligible? || @selected || @skip_override
    if (blocker = active_work_blocker)
      return failure("#{ACTIVE_WORK_LOCK_ERROR}: #{blocker.message}", reason_code: blocker.reason_code)
    end
    # A linear Epic implements one child at a time. A failed child does not
    # hold the turn, so a sibling may be running; reopening this Workflow now
    # would run both at once. Reported as an active-work lock so auto-retry
    # reschedules instead of giving up.
    # One active Run per Step. A Step can be failed while its Run is still
    # live; retrying it would run the Step twice at once.
    active_step_id = Run.active.where(step_id: recovery_branch.map(&:id)).pick(:step_id)
    if active_step_id
      return failure("Step ##{active_step_id} still has an active Run; wait for it to finish before retrying.")
    end

    if from_source?
      stage_source_retry!(checks.retry_point, failed_step)
    elsif parent_session_id.blank? && WorkflowWorkspaceRecovery.holder_gone?(workflow)
      WorkflowWorkspaceLifecycle.clear_routing_affinity!(workflow, actor: "retry_step", reason: "workspace holder unavailable")
      @disable_session_resume = true
    end
    # An optional review's override is consumed here. A required review's is
    # consumed by its resumer, which records it on the failed vote first.
    if @skip_override && !@skip_override.reload.consumed?
      WorkflowOutcomeOverrides::ReviewGate.new(workflow, failed_step).consume!(@skip_override)
    end
    consume_step_remediation_override!(recovery_source_step)
    reopen_workflow_for_retry!
    if grade_loop_restart_retry?(failed_step)
      restart_step = restart_grade_loop!(failed_step)
      if workflow.landing_workflow?
        job = workflow.job
        job.update_columns(landing_failure_reason: nil, landing_failure_code: nil) if job.landing_failure_reason.present? || job.landing_failure_code.present?
      end

      run = create_run_for!(restart_step)
      return Result.new(run: run, workflow: workflow, step: restart_step, error: nil, reason_code: nil)
    end

    if grade_loop_failure?(failed_step)
      recover_grade_loop_iteration!(failed_step)
      run = create_run_for!(failed_step)
      return Result.new(run: run, workflow: workflow, step: failed_step, error: nil, reason_code: nil)
    end

    sibling_graders = self.class.failed_grader_siblings(failed_step)

    rewound_branch = if recovery_source_step != failed_step
      rewind_recovery_branch!(recovery_branch)
    else
      reopen_step!(failed_step)
      [ failed_step ]
    end
    sibling_graders.each { |sibling| reopen_step!(sibling) }
    reopen_collect_barrier_after_grader!(failed_step)
    revive_cancelled_downstream_steps!(failed_step)

    if workflow.landing_workflow?
      job = workflow.job
      job.update_columns(landing_failure_reason: nil, landing_failure_code: nil) if job.landing_failure_reason.present? || job.landing_failure_code.present?
    end

    if @skip_override
      unless failed_step.skip_with_reason!("operator_review_skip")
        raise WorkflowOutcomeOverrides::Resumer::ResumeFailed, I18n.t("repairs.choice_stale")
      end
      StepDispatcher.advance_from(failed_step.reload)
      return Result.new(run: @skip_override.step.latest_run, workflow:, step: failed_step, error: nil)
    end

    run = create_run_for!(failed_step)
    rewound_branch.drop(1).each { |step| create_run_for!(step) }
    sibling_graders.each { |sibling| create_run_for!(sibling) }

    Result.new(run: run, workflow: workflow, step: failed_step, error: nil, reason_code: nil)
  end

  def rerun_graders!(batch)
    unless batch.identity == @verified_batch
      return failure(I18n.t("repairs.availability.source_unavailable"), reason_code: "source_unavailable")
    end

    reopen_workflow_for_retry!
    batch.shards.each do |step|
      # A setup failure on the new Run must not inherit the old exit status.
      step.details = step.details.to_h.except(*%w[
        outcome outcome_reason exit_code output log_bytes log_path timed_out silent_timed_out
        stopped operator_killed process_outcome duration_s failure_code cancelled repeated_timeout accepted_failure
      ])
      reopen_step!(step)
    end
    batch.collector.details = batch.collector.details.to_h.except(
      Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY, "failure_code"
    )
    revive_terminal_step!(batch.collector)
    revive_cancelled_downstream_steps_after(batch.collector)
    runs = batch.shards.map { |step| create_run_for!(step) }
    Result.new(run: runs.first, workflow:, step: batch.shards.first, error: nil)
  end

  def targeted_failed_step
    return unless failed_step
    return failed_step if failed_step.workflow_id == workflow.id &&
      (failed_step.failed? || failed_step.cancelled? || declared_recovery_target?(failed_step) ||
        self.class.unstarted_retry_behind_failure?(failed_step) ||
        cancelled_grade_loop_restart_target?(failed_step) ||
        self.class.failed_step_for(workflow)&.id == failed_step.id)

    raise ArgumentError, "targeted retry Step must be failed, cancelled, or a declared recovery target in Workflow ##{workflow.id}"
  end

  public

  # Side-effect-free and shared by request-time preflight and locked execution.
  # A recovery plan may target an earlier Step than the one holding the failure
  # evidence, so resolve that source before asking the remediation resolver.
  def resume_eligibility(candidate = nil)
    target = candidate || targeted_failed_step || self.class.failed_step_for(workflow)
    raise ArgumentError, "No failed step to retry." unless target

    target = self.class.infrastructure_failed_grader_for(target) ||
      self.class.infrastructure_failed_grader_for(recovery_source_step_for(target)) ||
      target
    source = recovery_source_step_for(target)
    remediation = if terminal_merge_train_rebuild_required?
      Remediation[:rebuild_unit, source: :work_definition]
    else
      remediation_for(source)
    end
    ResumeEligibility.new(step: target, source_step: source, remediation: remediation)
  end

  private

  def from_source? = @availability_operation == :retry_from_source

  def stage_source_retry!(point, step)
    @disable_session_resume = true
    WorkflowWorkspaceLifecycle.clear_routing_affinity!(workflow, actor: "retry_from_source", reason: "fresh checkout", storage_lost: false)
    workflow.delete_artifacts!(WorkflowWorkspace::CLONE_CHECKOUT_RECOVERY_ARTIFACT)
    evidence = { "source" => point.source, "ref" => point.ref, "sha" => point.sha,
      "excluded_from_checkout" => %w[unpublished_commits uncommitted_changes local_session] }
    workflow.set_artifact!("pending_source_retry", evidence)
    workflow.workflow_warnings.create!(
      job: workflow.job, step:, kind: "retry_from_source", severity: "medium", evidence:,
      title: I18n.t("repairs.source_warning", source: point.source, sha: point.sha)
    )
  end

  def declared_recovery_target?(step)
    step.succeeded? && recovery_source_step_for(step) != step
  end

  # A grade loop whose iteration was cancelled restarts from its succeeded
  # fanout. failed_step_for picks that fanout, so a caller that hands it back
  # as the explicit target -- the Job page and dashboard asking whether Retry
  # can run -- must get the same answer instead of an ArgumentError.
  def cancelled_grade_loop_restart_target?(step)
    step.succeeded? && self.class.send(:cancelled_grade_loop_restart_step_for, workflow)&.id == step.id
  end

  def retry_parent_session_id
    return Steps::Base::DISABLE_AGENT_RESUME if disable_session_resume

    parent_session_id
  end

  # Resolved through the one remediation rule rather than asking the work
  # definition's retry policy directly. The policy is still what answers --
  # it is tier 3 of that rule -- but going through the resolver is what lets a
  # step or template override take precedence later without this call site
  # learning about them.
  def remediation_for(failed_step)
    return Remediation[:resume_step, source: :step_override] if parent_session_id.present?

    problem = problem_for(failed_step)
    remediation = Remediation::Resolver.call(
      problem:,
      step: failed_step,
      workflow: workflow
    )
    # Replacing the workspace resolves the reason these declarations normally
    # require a restart. Explicit overrides and WorkDefinition vetoes still win.
    replace_workspace = remediation.source == :step_declaration && remediation.restart_workflow? &&
      problem&.code.in?(WORKSPACE_FAILURES)
    restore_revision = remediation.source.in?(%i[step_declaration problem_default]) &&
      Problem::REQUIRED_REVISIONS.key?(problem&.code)
    if from_source? && (replace_workspace || restore_revision)
      policy = WorkDefinitions.for(workflow.work_unit&.kind || workflow.trigger_kind).retry_policy
      return Remediation[:resume_step, source: :step_declaration] if policy.allows_recovery?(:resume_step, failed_step)
    end
    self.class.normalize_declared_remediation(remediation)
  end

  def self.normalize_declared_remediation(remediation)
    return remediation unless remediation.source == :step_declaration
    return remediation if remediation.action.in?(%i[restart_workflow rebuild_unit defer escalate fail])

    Remediation[:resume_step, source: :step_declaration]
  end

  # A step-instance remediation override (Remediation::Resolver tier 1) is a
  # runtime patch for one retry, not a standing policy for that step. Reopening
  # the step does not clear its `details`, so leaving the override behind would
  # let it quietly govern a later, unrelated failure of the same step -- the
  # merge-train case would keep resuming in place long after the assembly it
  # was protecting had become stale. Consumed here, once the override has
  # actually decided this retry.
  def consume_step_remediation_override!(failed_step)
    details = failed_step.details.to_h
    return if details["remediation"].blank?

    failed_step.update!(details: details.except("remediation"))
  end

  def problem_for(failed_step)
    code = self.class.failure_evidence_run(failed_step)&.run_failure_classification&.classification ||
      failed_step.details.to_h["failure_code"]
    Problem::Kind.resolve(code)&.then { |entry| Problem[entry.code] }
  end

  public

  def active_work_blocker
    lock_keys = lock_keys_for_retry
    owners = WorkUnits::Ownership.active_units_for_lock_keys(lock_keys)
    lock_keys.each do |lock_key|
      owner = owners[lock_key]
      next unless owner
      next if same_runtime_lock_owner?(owner)

      return blocker_for(work_unit: owner)
    end

    sibling = StepDispatcher.epic_sibling_implementation_running(workflow)
    blocker_for(workflow: sibling, work_unit: sibling&.work_unit) if sibling
  end

  private

  def blocker_for(workflow: nil, work_unit: nil)
    workflow ||= Workflow.find_by(id: work_unit&.workflow_id)
    Blocker.new(
      reason_code: ACTIVE_WORK_LOCK_ERROR,
      workflow_id: workflow&.id,
      workflow_slug: workflow&.slug,
      work_unit_id: work_unit&.id
    )
  end

  # Takes the Step's row lock, the same one StepDispatcher.create_run_and_enqueue
  # holds: if the dispatcher already started a Run on the reopened Step, reuse
  # it instead of adding a second active Run.
  def create_run_for!(step)
    step.with_lock do
      existing = step.runs.active.order(:id).first
      return existing if existing

      build_run_for!(step)
    end
  end

  def passed_probe?
    return false unless @probe&.completed? && @probe.result_code == "passed"
    return false unless @probe.provider == @selected.provider && @probe.details.to_h["retry_choice"] == @choice

    source = @selected.locked_probe_source
    source && @probe.user_id == source.user_id && @probe.details.to_h["source_run_id"] == source.id &&
      source.artifacts.to_h["retry_probe_id"] == @probe.id
  end

  def build_run_for!(step)
    if @selected
      return step.runs.create!(job: workflow.job, trigger_kind: workflow.trigger_kind,
        iteration: step.iteration, parent_session_id: retry_parent_session_id,
        **(@ladder_attempt ? @selected.attributes.except(:artifacts) : @selected.attributes))
    end

    failover = declined_review_failover(step) unless agent_provider
    selected_provider = agent_provider || failover&.candidate&.provider || workflow.agent_provider
    same_provider = selected_provider == workflow.agent_provider
    retry_run = step.runs.create!(
      job: workflow.job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: selected_provider,
      provider_account: failover ? failover.provider_account : (workflow.provider_account if same_provider),
      model: failover ? failover.candidate.model : (workflow.model if same_provider),
      effort_level: failover ? failover.candidate.effort_level : (workflow.effort_level if same_provider),
      iteration: step.iteration,
      parent_session_id: retry_parent_session_id,
      prompt: prompt
    )
    if failover
      JobLog.append!(run: retry_run, kind: "system",
        chunk: "#{step.kind}: #{failover.original_candidate&.provider || workflow.agent_provider} ended the review " \
          "without a verdict; this retry runs on #{selected_provider}")
    end
    retry_run
  end

  # A reviewer that ends its review without submitting a verdict gets the
  # same answer when asked again, and the second miss fails a required
  # review. The retry goes to another provider the review's routing names,
  # when one is usable (ProviderRouting::AvailabilitySelector,
  # declined_providers). That the reviewer never submitted is the signal;
  # what it wrote is never read.
  def declined_review_failover(step)
    return if Step::Kind.review_gate_for(step.kind).blank? || workflow.provider_routing_holds.active.exists?

    details = step.details.to_h
    return if details["panel_member"] || details["panel_execution"] || details["reviewer_target"].present?

    declined = step.runs.where(state: "failed").joins(:run_diagnostic)
      .where(run_diagnostics: { problem_code: Steps::AdversarialReview::MISSING_TOOL_CALL_PROBLEM_CODE })
      .distinct.pluck(:agent_provider).compact
    return if declined.empty?

    selection = ProviderRouting::AvailabilitySelector.call(
      job: workflow.job, task_key: step.kind, trigger: StepDispatcher.provider_invocation_for(step),
      workflow_trigger_kind: workflow.trigger_kind, workflow:, declined_providers: declined,
      original_candidate: ProviderRouting::AvailabilitySelector.candidate(provider: workflow.agent_provider)
    )
    candidate = selection.candidate
    selection if candidate && !selection.held? && !declined.include?(candidate.provider)
  end

  def reopen_step!(step)
    if step.failed?
      step.reopen!
      step.save!
    elsif step.cancelled? && (step.runs.none? || retryable_cancelled_grade_loop_step?(step))
      revive_cancelled_step!(step)
    elsif self.class.unstarted_retry_behind_failure?(step)
      # Already queued: the retry that never started reopened it.
      nil
    else
      raise Error, "Step #{step.id} cannot be reopened from #{step.state}"
    end
  end

  # A branch recovery target can precede the Step that recorded the failure.
  # Re-enter the whole completed branch so every validation step judges the
  # new branch head, then let the trailing publication run again. The failed
  # publication remains the source of remediation evidence even though the
  # new Run starts at the earlier branch-head Step.
  def recovery_branch_for(target, through:)
    branch = []
    cursor = target
    while cursor
      branch << cursor
      break if cursor.id == through.id

      cursor = cursor.next_step
    end
    unless branch.last&.id == through.id
      raise Error, "Recovery target Step #{target.id} does not lead to source Step #{through.id}"
    end
    if branch.any? { |step| !step.terminal? }
      states = branch.to_h { |step| [ step.id, step.state ] }
      raise Error, "Recovery branch contains active Steps: #{states.inspect}"
    end

    branch
  end

  def rewind_recovery_branch!(branch)
    Step.transaction do
      branch.each { |step| revive_terminal_step!(step) }
    end
    branch
  end

  def recovery_source_step_for(target)
    return target unless target.succeeded?

    candidates = Workflows::StepPreloader.sorted(
      workflow.steps.where(state: "failed").where("position >= ?", target.position), descending: true
    )
    candidates.find do |candidate|
      self.class.send(:declared_recovery_target, candidate).id == target.id
    end || target
  end

  def retryable_cancelled_grade_loop_step?(step)
    latest_run = step.latest_run
    grade_loop_failure?(step) && (latest_run&.failed? || latest_run&.cancelled?)
  end

  def grade_loop_restart_retry?(step)
    restart_grade_loop && grade_loop_failure?(step)
  end

  def grade_loop_failure?(step)
    self.class.send(:grade_loop_failure?, step)
  end

  # Infrastructure recovery must stay inside the current retry-until loop.
  # Reopen the failed fanout and the materialized children that terminal
  # workflow cleanup cancelled; the fanout is idempotent and will reuse that
  # iteration's grader graph. Only an explicit operator retry may append a
  # fresh loop with a new loop_id and reset iteration count.
  def recover_grade_loop_iteration!(fanout)
    # A recovery plan reruns the iteration from its fanout, which succeeded:
    # rewind from it through the failed source as the general path does,
    # rather than reopening it as if it had failed.
    source = recovery_source_step_for(fanout)
    if fanout.succeeded? && source != fanout
      rewind_recovery_branch!(recovery_branch_for(fanout, through: source))
    else
      reopen_step!(fanout)
    end
    workflow.steps
      .where(loop_id: fanout.loop_id, iteration: fanout.iteration, state: "cancelled")
      .where(kind: self.class.recovery_loop_kinds(Steps::GradeLoopMember, role: :fanout_member) +
        self.class.recovery_loop_kinds(Steps::GradeLoopMember, role: :collector))
      .find_each do |step|
        revive_cancelled_step!(step)
      end
    revive_cancelled_downstream_steps!(fanout)
  end

  def restart_grade_loop!(fanout)
    loop_node = retry_until_loop_node_for(fanout)
    raise Error, "Step #{fanout.id} is not in a retry-until grade loop" unless loop_node

    continuation = grade_loop_continuation_after(fanout)
    anchor = loop_restart_anchor_for(fanout, continuation: continuation)
    continuation ||= anchor.next_step
    insertion_position = anchor.position + 1
    new_loop_id = SecureRandom.uuid
    new_steps = []

    Step.transaction do
      supersede_grade_loop!(fanout, restart_loop_id: new_loop_id)
      cancel_superseded_grade_loop_active_descendants!(fanout.loop_id, restart_loop_id: new_loop_id)

      step_kinds = initial_retry_until_step_kinds(loop_node)
      workflow.steps.where("position >= ?", insertion_position).update_all(
        [ "position = position + ?", step_kinds.size ]
      )

      new_steps = step_kinds.map.with_index do |kind, index|
        Step.create!(
          workflow: workflow,
          kind: kind,
          position: insertion_position + index,
          iteration: 1,
          loop_id: new_loop_id,
          placement_policy: placement_policy_for(kind),
          details: { "manual_grade_loop_restart" => true, "restarted_from_loop_id" => fanout.loop_id }
        )
      end

      ([ anchor ] + new_steps).each_cons(2) { |step, next_step| step.update!(next_step_id: next_step.id) }
      new_steps.last.update!(next_step_id: continuation&.id)
      wire_restart_dependencies!(anchor: anchor, new_steps: new_steps, continuation: continuation)
      revive_cancelled_downstream_steps_after(new_steps.last)
      record_grade_loop_restart!(fanout, new_steps.first)
    end

    new_steps.first
  end

  def retry_until_loop_node_for(step)
    dispatcher = StepDispatcher.new(workflow, advancing_from: step)
    loop_node = dispatcher.send(:loop_node_for, step)
    return unless loop_node&.fetch("type", nil) == "retry_until"
    return unless Array(loop_node["check"]).map(&:to_s).any? do |kind|
      handler = Step::Kind.handler_for(kind)
      handler.recovery_loop_family == :grade && handler.recovery_loop_role == :collector
    end

    loop_node
  end

  def initial_retry_until_step_kinds(loop_node)
    if loop_node.fetch("repair_first", true)
      Array(loop_node["repair"]).map(&:to_s) + Array(loop_node["check"]).map(&:to_s)
    else
      Array(loop_node["check"]).map(&:to_s)
    end
  end

  def grade_loop_continuation_after(fanout)
    workflow.steps
      .where("position > ?", fanout.position)
      .where(loop_id: nil)
      .reorder(:position, :id)
      .first
  end

  def loop_restart_anchor_for(fanout, continuation:)
    scope = workflow.steps.where("position >= ?", fanout.position).where.not(loop_id: nil)
    scope = scope.where("position < ?", continuation.position) if continuation
    scope.reorder(position: :desc, id: :desc).first || fanout
  end

  def supersede_grade_loop!(fanout, restart_loop_id:)
    workflow.steps.where(loop_id: fanout.loop_id).find_each do |step|
      details = step.details.to_h.merge(
        "superseded_by_manual_grade_loop_restart" => true,
        "manual_grade_loop_restart_loop_id" => restart_loop_id,
        "manual_grade_loop_restart_at" => Time.current.iso8601
      )
      if self.class.retry_until_barrier_step?(step)
        details[Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY] = true
      end
      step.update_details_columns!(details, updated_at: Time.current)
    end
  end

  def cancel_superseded_grade_loop_active_descendants!(loop_id, restart_loop_id:)
    now = Time.current
    old_steps = workflow.steps.where(loop_id: loop_id)
    active_runs = Run.where(step_id: old_steps.select(:id)).active.to_a
    active_run_ids = active_runs.map(&:id)

    request_superseded_process_kill!(active_run_ids)

    active_runs.each do |run|
      RunResourceSummary.refresh_for(run.reload) if run.cancel_columns_if_active!(finished_at: now, updated_at: now)
    end

    old_steps.where(state: Step::ACTIVE_STATES).find_each do |step|
      step.update_columns(
        state: "cancelled",
        finished_at: now,
        cancellation_reason: "manual_grade_loop_restart",
        details: step.details.to_h.merge(
          "cancelled_by" => "manual_grade_loop_restart",
          "manual_grade_loop_restart_loop_id" => restart_loop_id,
          "superseded_active_work_cancelled_at" => now.iso8601
        ),
        updated_at: now
      )
    end
  end

  def request_superseded_process_kill!(run_ids)
    return if run_ids.empty?

    SpawnedProcess.running.where(run_id: run_ids).find_each(&:request_kill!)
  rescue StandardError => e
    Rails.logger.warn("[RetryFailedStepEnqueuer] failed to request superseded grade-loop process kills for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
  end

  def reopen_workflow_for_retry!
    workflow.reopen!
    clear_workflow_failure_reason!
    replan_defaulted_placement!
    workflow.save!
    workflow.sync_work_unit_running! if workflow.running? && workflow.work_unit && !workflow.work_unit.running?
  end

  # A Workflow keeps the placement it was planned with, so a retry of one that
  # fell back to the Linux default would fail the same way forever after its
  # repository (or its branch's .syrus.yml) declared a different OS. When the
  # placement was only the default and no Step has succeeded yet, nothing in
  # the workspace ties the Workflow to its worker, so the retry plans again and
  # takes whatever is declared now. A declared placement is never replaced,
  # and a Workflow that has done work keeps the worker that holds it.
  def replan_defaulted_placement!
    return unless workflow.planned_execution_requirement.source == "defaulted"
    return if workflow.steps.where(state: "succeeded").exists?

    requirement = workflow.job.ensure_planned_execution_requirements!
    return if requirement.source == "defaulted"

    requirement.assign_to(workflow)
  end

  def clear_workflow_failure_reason!
    workflow.failure_reason = nil if workflow.respond_to?(:failure_reason=)
    artifacts = workflow.artifacts.to_h
    return unless artifacts.key?("failure_reason")

    workflow.artifacts = artifacts.except("failure_reason")
  end

  def placement_policy_for(kind)
    Step::Kind.fetch(kind).placement_policy_for(workflow.job.repository)
  end

  def wire_restart_dependencies!(anchor:, new_steps:, continuation:)
    ([ anchor ] + new_steps).each_cons(2) do |dependency, dependent|
      dependent.update!(depends_on_ids: [ dependency.id ])
    end

    return unless continuation

    ids = continuation.depends_on_step_ids
    if ids.empty?
      continuation.update!(depends_on_ids: [ new_steps.last.id ])
    elsif ids.include?(anchor.id)
      continuation.update!(depends_on_ids: ids.map { |id| id == anchor.id ? new_steps.last.id : id })
    end
  end

  def record_grade_loop_restart!(old_fanout, new_fanout)
    workflow.set_artifact!(
      "manual_grade_loop_restarts",
      Array(workflow.artifact("manual_grade_loop_restarts")) + [ {
        "restarted_at" => Time.current.iso8601,
        "from_loop_id" => old_fanout.loop_id,
        "from_iteration" => old_fanout.iteration,
        "new_loop_id" => new_fanout.loop_id,
        "new_step_id" => new_fanout.id
      } ]
    )
  end

  def lock_keys_for_retry
    workflow.work_definition.lock_keys_for(
      job: workflow.job,
      member_jobs: member_jobs_for_retry,
      artifacts: workflow.artifacts.to_h
    )
  end

  def member_jobs_for_retry
    unit = workflow.work_unit
    jobs = unit&.work_unit_members&.includes(:job)&.order(:id)&.map(&:job)&.compact
    jobs.presence || [ workflow.job ].compact
  end

  def same_runtime_lock_owner?(owner)
    unit = workflow.work_unit
    return false unless owner && unit
    return true if owner.id.to_i == unit.id.to_i

    owner.workflow_id.present? && owner.workflow_id.to_i == workflow.id.to_i
  end

  def revive_cancelled_downstream_steps!(failed_step)
    revive_cancelled_downstream_steps_after(failed_step)
  end

  def revive_cancelled_downstream_steps_after(step)
    cursor = downstream_start_after(step)
    while cursor
      if cursor.cancelled? && cursor.runs.none?
        revive_cancelled_step!(cursor)
      end
      cursor = cursor.next_step
    end
  end

  CANCELLATION_DETAIL_KEYS = Step::CANCELLATION_DETAIL_KEYS + %w[
    manual_grade_loop_restart_loop_id
    superseded_active_work_cancelled_at
  ].freeze

  # Goes through update_details_columns! so externalized keys (grader output)
  # stay in the side table instead of being written back inline.
  def revive_cancelled_step!(step)
    attributes = revived_cancelled_step_attributes(step)
    step.update_details_columns!(attributes.delete(:details), **attributes)
  end

  def revive_terminal_step!(step)
    attributes = revived_cancelled_step_attributes(step)
    step.update_details_columns!(attributes.delete(:details), **attributes)
  end

  def revived_cancelled_step_attributes(step)
    {
      state: "queued",
      started_at: nil,
      finished_at: nil,
      cancellation_reason: nil,
      details: step.details.to_h.except(*CANCELLATION_DETAIL_KEYS),
      updated_at: Time.current
    }
  end

  # A grader Step's own `next_step` pointer is topology-dependent: under the
  # distributed-projection fanout it points straight at grader_collect, but
  # the default legacy fanout chains graders serially (g1 -> g2 -> ... ->
  # grader_collect) -- so the *primary* failed grader picked by
  # failed_grader_before_collect (the highest-position one that's still
  # failed) can have a later, already-succeeded sibling between it and
  # grader_collect. Walking `next_step` from that primary would land on the
  # sibling grader, not the collect barrier, and silently skip reopening it.
  # Looking the collect step up directly by loop_id/iteration is correct
  # under either topology.
  def downstream_start_after(failed_step)
    unless self.class.recovery_loop_member?(failed_step, Steps::GradeLoopMember, role: :fanout_member)
      return failed_step.next_step
    end

    collect_step_for(failed_step)&.next_step
  end

  def collect_step_for(failed_step)
    workflow.steps.find_by(
      kind: self.class.recovery_loop_kinds(Steps::GradeLoopMember, role: :collector),
      loop_id: failed_step.loop_id,
      iteration: failed_step.iteration
    )
  end

  def reopen_collect_barrier_after_grader!(failed_step)
    return unless self.class.recovery_loop_member?(failed_step, Steps::GradeLoopMember, role: :fanout_member)

    collect = collect_step_for(failed_step)
    return unless collect&.failed? || (collect&.cancelled? && collect.runs.none?)

    revive_cancelled_step!(collect)
  end

  def rebuild_merge_train
    train_id = workflow.artifact("merge_train_id")
    train = MergeTrain.find_by(id: train_id)
    return failure("Merge train record not found - contact an admin or operator to rebuild the merge train.") unless train

    WorkUnits::TerminalWorkflowSync.call(workflow)

    rebuild = rebuild_train(train)
    rebuilt_workflow = rebuild.workflow
    unless rebuilt_workflow
      reason = rebuild_blocker_reason(train).presence ||
        "merge-train dispatch was blocked by a concurrent state change"
      return failure("#{train_rebuild_label(train)} is not ready for a merge-train rebuild: #{reason}.")
    end

    run = rebuilt_workflow.latest_run
    return failure("Merge-train rebuild did not enqueue a run.") unless run

    Result.new(run: run, workflow: rebuilt_workflow, step: run.step, error: nil, reason_code: nil)
  end

  def merge_train_for_lock_order
    train_id = workflow.artifact("merge_train_id")
    MergeTrain.find_by(id: train_id) if train_id.present?
  end

  def merge_train_epic
    train_id = workflow.artifact("merge_train_id")
    return if train_id.blank?

    MergeTrain.find_by(id: train_id)&.epic
  end

  def rebuild_train(train)
    if train.bundle_backed?
      LandingRetrier.rebuild_job_bundle!(train.repository, source_train: train)
    else
      LandingRetrier.rebuild_epic_merge_train!(train.epic, source_train: train)
    end
  end

  def rebuild_blocker_reason(train)
    if train.bundle_backed?
      JobBundleDispatcher.blocker_reason(train.repository, bypass_cooldown: true)
    else
      MergeTrainDispatcher.blocker_reason(train.epic, bypass_cooldown: true)
    end
  end

  def train_rebuild_label(train)
    train.bundle_backed? ? "Job bundle" : "Epic"
  end

  def terminal_merge_train_rebuild_required?
    return false unless workflow.trigger_kind == "merge_train"

    train_id = workflow.artifact("merge_train_id")
    return false if train_id.blank?

    train = MergeTrain.find_by(id: train_id)
    train&.state.in?(%w[failed cancelled])
  end

  def failure(message, reason_code: nil)
    Result.new(run: nil, workflow: workflow, step: nil, error: message, reason_code: reason_code)
  end
end
