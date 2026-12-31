module Repairs
  class Availability
    OPERATIONS = %w[
      retry_step retry_from_source resume_session answer_question rerun_graders repair_ci new_attempt rebase
      resolve_divergence rebuild_train eject_member release_lock recheck_external switch_provider increase_budget
      override_placement override_gate hold close_no_change abandon reconcile fix_config deploy_fix wait break_glass
      approve reopen
    ].freeze

    Entry = Data.define(:operation, :status, :reason_code, :message) do
      def available? = status == "available"
      def disabled? = status == "disabled"
      def hidden? = status == "hidden"

      def as_json(*)
        { operation:, status:, available: available?, reason_code:, message: }.compact
      end
    end

    def self.for(job) = new(job).entries

    def initialize(job, workflow: nil, can_release_lock: true)
      @job = job
      @can_release_lock = can_release_lock
      @workflow = Recovery::WorkflowSelection.for(job, workflow:)
    end

    def entries
      OPERATIONS.index_with { |operation| public_send(operation) }
    end

    def rebuild_train = train_entry(:rebuild_train)
    def eject_member = train_entry(:eject_member, eject: job.id)

    def retry_step = retry_gates(:retry_step)

    def retry_from_source
      gates = retry_gates(:retry_from_source)
      return gates unless gates.available?
      return hidden(:retry_from_source, :not_applicable) unless source_retry_needed?
      return disabled(:retry_from_source, :active_work_lock) if WorkUnits::Ownership.active_for_job?(job)
      eligibility = RetryWorkflowEligibility.call(job:, workflow:)
      return disabled(:retry_from_source, eligibility.code) unless eligibility.eligible?
      return disabled(:retry_from_source, :source_unavailable) unless retry_point && required_revision_present?

      gates
    end

    def rerun_graders
      return hidden(:rerun_graders, :not_applicable) unless workflow&.failed? && !job.closed?
      return disabled(:rerun_graders, :fresh_confirmation_required) if ManualAgenticRun.requires_fresh_confirmation?(workflow)
      return disabled(:rerun_graders, :not_latest_workflow) unless workflow.latest_for_job?
      return hidden(:rerun_graders, :not_applicable) if job.no_change_needed? || workflow.infrastructure_workflow? ||
        workflow.artifact("branch_divergence_recovery").present?
      return hidden(:rerun_graders, :not_applicable) unless grader_rerun
      return disabled(:rerun_graders, :active_run) if job.runs.active.exists?
      return disabled(:rerun_graders, :active_work_lock) if retry_blocker || WorkUnits::Ownership.active_for_job?(job)
      return disabled(:rerun_graders, :merge_train_dispatch_blocked) if merge_train_dispatch_blocked?
      eligibility = RetryWorkflowEligibility.call(job:, workflow:)
      return disabled(:rerun_graders, eligibility.code) unless eligibility.eligible?
      unless RunQueueResolver.new(workflow:).all_candidates_placeable?(grader_rerun.shards)
        return disabled(:rerun_graders, :no_capable_worker)
      end

      available(:rerun_graders)
    end

    def grader_rerun
      return @grader_rerun if defined?(@grader_rerun)

      @grader_rerun = GraderRerun.for(workflow, failed_step)
    end

    def retry_point
      return @retry_point if defined?(@retry_point)

      @retry_point = WorkflowWorkspaceRecovery.new(workflow:).retry_point
    end

    def resume_session
      return hidden(:resume_session, :terminal_job) if job.closed?
      return hidden(:resume_session, :resume_unavailable) if resume_unavailable_problem?
      return hidden(:resume_session, :no_failed_workflow) unless workflow&.failed?
      return disabled(:resume_session, :fresh_confirmation_required) if ManualAgenticRun.requires_fresh_confirmation?(workflow)
      return disabled(:resume_session, :not_latest_workflow) unless workflow.latest_for_job?
      return disabled(:resume_session, :workspace_lost) if workspace_unusable?
      return disabled(:resume_session, :active_run) if job.active_runtime_work?
      return disabled(:resume_session, :active_work_lock) if retry_blocker
      return hidden(:resume_session, :session_missing) unless resumable_run

      available(:resume_session)
    end

    def answer_question
      question = active_question
      return hidden(:answer_question, :no_parked_question) unless question

      Entry.new(operation: "answer_question", status: "available", reason_code: nil, message: message(:available))
    end

    def new_attempt
      preflight = RetryJobs::Modes::Implementation.new(job: job).preflight
      preflight.eligible? ? available(:new_attempt) : disabled(:new_attempt, :new_attempt_unavailable)
    end

    def approve
      return hidden(:approve, :not_implemented) unless job.implemented? && !job.investigation?
      return disabled(:approve, :auto_merge_disabled) unless job.auto_merge_enabled?
      return disabled(:approve, :revision_stale) unless current_entity_revision == job.entity_revision

      available(:approve)
    end

    def reopen
      return hidden(:reopen, :not_closed) unless job.closed?
      return hidden(:reopen, :infrastructure_job) if job.infrastructure?
      return disabled(:reopen, :transition_not_allowed) unless job.may_reopen?

      available(:reopen)
    end

    def rebase
      return disabled(:rebase, :missing_pull_request) unless job.pr_number.present? || job.external_pr_number.present?
      return disabled(:rebase, :terminal_job) if job.closed? || job.no_change_needed?
      return disabled(:rebase, :rebase_in_progress) if RebaseWorkflowSelector.active_for_stack?(job)
      return disabled(:rebase, :merge_train_in_progress) if RebaseWorkflowSelector.active_merge_train_for_stack?(job)

      available(:rebase)
    end

    def repair_ci
      eligibility = RepairPreflight.ci_repair(job: job)
      eligibility.eligible? ? available(:repair_ci) : disabled(:repair_ci, :active_work_lock)
    end

    NO_CHANGE_CODES = %w[no_changes_produced pr_open_no_commits_between empty_commit].freeze

    def close_no_change
      return hidden(:close_no_change, :terminal_job) unless job.may_close?
      return hidden(:close_no_change, :delivery_evidence) if delivery_evidence?
      return hidden(:close_no_change, :existing_pull_request) if job.has_pull_request?
      return hidden(:close_no_change, :no_failed_workflow) unless workflow&.failed?
      return hidden(:close_no_change, :not_latest_workflow) unless workflow.latest_for_job?
      return hidden(:close_no_change, :no_change_evidence_missing) unless no_change_code

      available(:close_no_change)
    end

    def no_change_code
      return @no_change_code if defined?(@no_change_code)

      run = RetryFailedStepEnqueuer.failure_evidence_run(failed_step)
      codes = [
        workflow.problem&.code, failed_step&.failure_problem&.code, failed_step&.details.to_h["failure_code"],
        run&.run_failure_classification&.classification, run&.agent_outcome
      ]
      @no_change_code = codes.find { |code| NO_CHANGE_CODES.include?(code) }
    end

    def abandon
      return hidden(:abandon, :terminal_job) unless job.may_close?
      return hidden(:abandon, :delivery_evidence) if delivery_evidence?

      available(:abandon)
    end

    def hold
      return hidden(:hold, :terminal_job) if job.closed?
      return hidden(:hold, :already_paused) if job.manual_paused?
      return hidden(:hold, :no_relaunch) unless hold_reason

      available(:hold)
    end

    def hold_reason
      @hold_reason ||= relaunch_reason
    end

    def relaunch_reason
      return "runaway_protection" if job.runaway_protection.present?
      return "scheduled_retry" if job.auto_retry_attempts.pending.exists?
      "queued_relaunch" if job.workflows.where(state: "queued").where.not(id: job.workflows.minimum(:id)).exists?
    end

    def release_lock
      releasable_unit ? available(:release_lock) : hidden(:release_lock, :no_stale_lock)
    end

    def releasable_unit
      return unless @can_release_lock
      return @releasable_unit if defined?(@releasable_unit)

      @releasable_unit = RepairPreflight.releasable_unit(lock_keys: relevant_lock_keys)
    end

    def relevant_lock_keys
      keys = [ "job:#{job.id}" ]
      keys.concat(WorkDefinitions.landing_all_lane_keys_for(job)) if job.approved? || job.landing?
      keys
    end

    # Reconciliation checks its payload-specific preconditions at execution.
    def reconcile = available(:reconcile)

    # Emergency landing confirms a specific branch head independently of the repair ladder.
    def emergency_land
      return hidden(:emergency_land, :not_applicable) unless EmergencyLand::Lander.eligible_state?(job)
      return disabled(:emergency_land, :active_work_lock) if WorkUnits::Ownership.active_for_job_kind?(job, Workflows::BreakGlassRepair.trigger_kind)

      available(:emergency_land)
    end

    # Without a typed ladder, check applicable recovery actions directly.
    # Abandon and hold stop work. Reconcile needs a specific diagnosis and
    # CI repair's lock preflight alone does not establish a CI failure.
    UNCLASSIFIED_REPAIRS = (OPERATIONS - %w[break_glass abandon hold reconcile repair_ci]).freeze

    # Drop spent rungs and skip infeasible repairs. A pending retry still
    # owns the failure, even when its charge has advanced the cursor.
    def break_glass
      return hidden(:break_glass, :terminal_job) if job.closed?
      return disabled(:break_glass, :active_work_lock) if WorkUnits::Ownership.active_for_job_kind?(job, Workflows::BreakGlassRepair.trigger_kind)
      return disabled(:break_glass, :earlier_repair_available) if job.auto_retry_attempts.pending.exists?
      # Recovery selection also returns historical failures. Only the current
      # attempt can supply a ladder or the explicit reconfirmation exception.
      if workflow&.failed? && workflow.latest_for_job?
        return available(:break_glass) if ManualAgenticRun.requires_fresh_confirmation?(workflow)

        run = workflow.runs.where(state: "failed").reorder(id: :desc).first
        code = WorkEngine::RelaunchCircuit.problem(run) || workflow.problem_code
      end
      if code.blank?
        if ReconcileJobStatesJob::Plan.for(job) || UNCLASSIFIED_REPAIRS.any? { |op| public_send(op).available? }
          return disabled(:break_glass, :earlier_repair_available)
        end

        return available(:break_glass)
      end

      ladder = RepairLadder.scenario(code)
      key = { job_id: job.id, agent_provider: run&.agent_provider.presence || workflow.agent_provider }
      canonical = RepairLadderCursor.canonical_code(**key, problem_code: code)
      cursor = RepairLadderCursor.find_by(**key, problem_code: canonical)
      used = [ cursor&.rung_index.to_i, WorkEngine::RelaunchCircuit.new(workflow, code).used ].max
      remaining = ladder.rungs.drop(used).take_while { |rung| !rung.break_glass? }
      if remaining.any? { |rung| public_send(rung.operation).available? }
        return disabled(:break_glass, :earlier_repair_available)
      end

      Entry.new(operation: "break_glass", status: "available", reason_code: "terminal_rung",
        message: I18n.t("repairs.availability.terminal_rung", code:, used:, history: ladder.operations.join(" → ")))
    end

    def recheck_external = variant_entry(:recheck_external)
    def switch_provider = variant_entry(:switch_provider)
    def increase_budget = variant_entry(:increase_budget)

    def agent_choices
      return @agent_choices if defined?(@agent_choices)

      @agent_choices = workflow&.failed? ? AgentRetry.new(failed_step).choices : []
    end

    def offered_choices
      agent_choices.select { |choice| variant_entry(choice.operation).available? }
    end

    def variant_entry(operation)
      return hidden(operation, :not_applicable) unless agent_choices.any? { |choice| choice.operation == operation.to_s }

      @variant_entries ||= {}
      @variant_entries[operation.to_s] ||= operator_retry(operation)
    end

    def operator_retry(operation)
      entry = retry_gates(operation, operator: true)
      return entry unless entry.available?
      return disabled(operation, :active_work_lock) if WorkUnits::Ownership.active_for_job?(job)

      eligibility = RetryWorkflowEligibility.call(job:, workflow:)
      eligibility.eligible? ? entry : disabled(operation, eligibility.code)
    end

    def resume_source_run = resumable_run

    def method_missing(name, ...)
      return hidden(name, :not_applicable) if OPERATIONS.include?(name.to_s)
      super
    end

    def respond_to_missing?(name, include_private = false) = OPERATIONS.include?(name.to_s) || super

    private

    attr_reader :job, :workflow

    def train_entry(operation, eject: nil)
      @failed_train = Train.latest(job) unless defined?(@failed_train)
      return hidden(operation, :not_applicable) unless @failed_train&.state == "failed"

      blocker = Train.new(@failed_train, eject:).blocker
      blocker ? disabled(operation, blocker) : available(operation)
    end

    def retry_gates(operation, operator: false)
      return hidden(operation, :terminal_job) if job.closed?
      return hidden(operation, :no_failed_workflow) unless workflow&.failed?
      return disabled(operation, :fresh_confirmation_required) if ManualAgenticRun.requires_fresh_confirmation?(workflow)
      return disabled(operation, :not_latest_workflow) unless workflow.latest_for_job?
      return disabled(operation, :workspace_lost) if (operator || operation == :retry_step) && workspace_unusable?
      return disabled(operation, :no_change_needed) if job.no_change_needed?
      return hidden(operation, :infrastructure_workflow) if workflow.infrastructure_workflow?
      return hidden(operation, :divergence_resolved) if workflow.artifact("branch_divergence_recovery").present?

      step = failed_step
      return disabled(operation, :no_failed_step) unless step
      refusal = if operator
        :remediation_requires_new_attempt unless RetryFailedStepEnqueuer.operator_resumable?(workflow, step)
      else
        RetryFailedStepEnqueuer.retry_refusal(workflow:, failed_step: step, from_source: operation == :retry_from_source)
      end
      return disabled(operation, refusal) if refusal
      return disabled(operation, :active_run) if active_retry_run?(step)
      return disabled(operation, retry_blocker.reason_code) if retry_blocker
      return disabled(operation, :merge_train_dispatch_blocked) if merge_train_dispatch_blocked?

      placement = RunQueueResolver.resolve_candidate(workflow:, step:)
      return disabled(operation, :no_capable_worker) if placement.blocked?

      available(operation)
    end

    def workspace_unusable?
      workflow.cleaned_up_at.present? || workflow.workspace_lifecycle_state == "storage_lost" ||
        workflow.artifact("pending_source_retry").present? ||
        failure_code.in?(RetryFailedStepEnqueuer::WORKSPACE_FAILURES)
    end

    def failure_code
      @failure_code ||= workflow.problem&.code ||
        RetryFailedStepEnqueuer.failure_evidence_run(failed_step)&.run_failure_classification&.classification ||
        failed_step&.details.to_h["failure_code"]
    end

    def source_retry_needed?
      workspace_unusable? || WorkflowWorkspaceRecovery.holder_gone?(workflow) ||
        Problem::REQUIRED_REVISIONS.key?(failure_code) ||
        (RepairLadder.scenario(failure_code).operations.include?(:retry_from_source) &&
          workflow.auto_retry_attempts.where(failure_classification: failure_code, skip_disposition: [ nil, "charged" ]).exists?)
    end

    # A generic durable checkout is insufficient when publication named
    # the missing commit. Check the exact pin again under the retry lock.
    def required_revision_present?
      return true unless Problem::REQUIRED_REVISIONS.key?(failure_code)

      run = RetryFailedStepEnqueuer.failure_evidence_run(failed_step)
      diagnostic = run&.run_diagnostic
      verdict = run&.run_failure_classification
      sha = Problem.resolve(diagnostic&.problem_code, evidence: diagnostic&.problem_evidence)&.required_revision ||
        Problem.resolve(verdict&.classification, evidence: verdict&.problem_evidence)&.required_revision ||
        workflow.problem&.required_revision
      sha.present? && retry_point.sha == sha
    end

    def delivery_evidence?
      return @delivery_evidence if defined?(@delivery_evidence)

      @delivery_evidence = job.landed_sha.present? || job.emergency_landed_at.present? || job.deployment_stage_statuses.exists?
    end

    def failed_step
      @failed_step ||= RetryFailedStepEnqueuer.failed_step_for(workflow) if workflow
    end

    def retry_blocker
      @retry_blocker ||= RetryFailedStepEnqueuer.preflight(workflow:) if workflow && failed_step
    end

    def active_retry_run?(step)
      return true if job.runs.active.exists?

      source = RetryFailedStepEnqueuer.resume_eligibility(workflow:, failed_step: step).source_step
      lower, upper = [ step.position, source.position ].minmax
      workflow.steps.where(position: lower..upper).joins(:runs).merge(Run.active).exists?
    end

    def resumable_run
      return unless workflow

      return @resumable_run if defined?(@resumable_run)

      session_run_id = ProviderSession.joins(run: :step)
        .where(steps: { workflow_id: workflow.id }, runs: { state: %w[failed cancelled] })
        .order(id: :desc).pick(:run_id)
      @resumable_run = session_run_id && Run.find_by(id: session_run_id)
    end

    def active_question
      @active_question ||= AgentQuestion.active.joins(:run).find_by(runs: { job_id: job.id })
    end

    def current_entity_revision
      @current_entity_revision ||= Job.where(id: job.id).pick(:entity_revision)
    end

    def resume_unavailable_problem?
      latest_failed_run = failed_step&.runs&.reorder(id: :desc)&.first
      code = workflow&.problem&.code || latest_failed_run&.run_failure_classification&.classification
      code == "agent_resume_unavailable"
    end

    def merge_train_dispatch_blocked?
      return false unless workflow.trigger_kind == "merge_train"
      train = MergeTrain.find_by(id: workflow.artifact("merge_train_id"))
      return false unless train

      if train.bundle_backed?
        JobBundleDispatcher.blocker_reason(train.repository, bypass_cooldown: true).present?
      else
        MergeTrainDispatcher.blocker_reason(train.epic, bypass_cooldown: true).present?
      end
    end

    def available(operation) = Entry.new(operation: operation.to_s, status: "available", reason_code: nil, message: message(:available))
    def disabled(operation, reason) = Entry.new(operation: operation.to_s, status: "disabled", reason_code: reason.to_s, message: message(reason))
    def hidden(operation, reason) = Entry.new(operation: operation.to_s, status: "hidden", reason_code: reason.to_s, message: message(reason))

    def message(reason)
      I18n.t("repairs.availability.#{reason}", default: I18n.t("repairs.availability.unavailable"))
    end
  end
end
