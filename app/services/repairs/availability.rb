module Repairs
  class Availability
    OPERATIONS = %w[
      retry_step retry_from_source resume_session answer_question rerun_graders repair_ci new_attempt rebase
      resolve_divergence rebuild_train eject_member release_lock recheck_external switch_provider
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
    def self.check(job, operation, **context) = new(job).public_send("#{operation}_availability", **context)

    def initialize(job)
      @job = job
      @workflow = Recovery::WorkflowSelection.for(job)
    end

    def entries
      OPERATIONS.index_with { |operation| public_send(operation) }
    end

    def retry_step
      return hidden(:retry_step, :no_failed_workflow) unless workflow&.failed?
      return disabled(:retry_step, :not_latest_workflow) unless workflow.latest_for_job?
      return disabled(:retry_step, :workspace_lost) if workflow.cleaned_up_at.present?
      return disabled(:retry_step, :no_change_needed) if job.no_change_needed?
      return hidden(:retry_step, :infrastructure_workflow) if workflow.infrastructure_workflow?
      return hidden(:retry_step, :divergence_resolved) if workflow.artifact("branch_divergence_recovery").present?

      step = failed_step
      return disabled(:retry_step, :no_failed_step) unless step
      return disabled(:retry_step, :remediation_requires_new_attempt) unless RetryFailedStepEnqueuer.resumable?(workflow:, failed_step: step)
      return disabled(:retry_step, :active_run) if active_retry_run?(step)
      return disabled(:retry_step, retry_blocker.reason_code) if retry_blocker
      return disabled(:retry_step, :merge_train_dispatch_blocked) if merge_train_dispatch_blocked?

      placement = RunQueueResolver.resolve_candidate(workflow:, step:)
      return disabled(:retry_step, :no_capable_worker) if placement.blocked?

      available(:retry_step)
    end

    def retry_from_source
      result = RetryJobs::Modes::Auto.new(job: job).preflight
      result.eligible? ? available(:retry_from_source) : disabled(:retry_from_source, :retry_unavailable)
    end

    def resume_session
      return hidden(:resume_session, :resume_unavailable) if resume_unavailable_problem?
      return hidden(:resume_session, :no_failed_workflow) unless workflow&.failed?
      return disabled(:resume_session, :not_latest_workflow) unless workflow.latest_for_job?
      return disabled(:resume_session, :workspace_lost) if workflow.cleaned_up_at.present?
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

    def repair_ci
      result = RepairPreflight.ci_repair(job: job)
      result.eligible? ? available(:repair_ci) : disabled(:repair_ci, :repair_ci_unavailable)
    end

    def rebase
      return hidden(:rebase, :no_pull_request) unless job.pr_number.present? || job.external_pr_number.present?
      return disabled(:rebase, :terminal_job) if job.closed? || job.no_change_needed?
      return disabled(:rebase, :active_rebase) if RebaseWorkflowSelector.active_for_stack?(job)
      return disabled(:rebase, :active_merge_train) if RebaseWorkflowSelector.active_merge_train_for_stack?(job)

      available(:rebase)
    end

    def reconcile
      result = RepairPreflight.reconcile_job_state(job: job, mode: "auto")
      result.eligible? ? available(:reconcile) : disabled(:reconcile, :state_already_consistent)
    end

    def cancel_stale_work_availability(workflow_ids: nil, run_ids: nil)
      result = RepairPreflight.cancel_stale_work(job: job, workflow_ids: workflow_ids, run_ids: run_ids)
      return available(:cancel_stale_work) if result.eligible?

      disabled(:cancel_stale_work, :no_stale_work)
    rescue ArgumentError
      disabled(:cancel_stale_work, :stale_work_changed)
    end

    def reconcile_job_state_availability(mode:)
      result = RepairPreflight.reconcile_job_state(job: job, mode: mode)
      result.eligible? ? available(:reconcile_job_state) : disabled(:reconcile_job_state, :state_already_consistent)
    end

    def emergency_land_availability(eligibility:)
      eligibility.eligible? ? available(:break_glass) : disabled(:break_glass, :github_not_mergeable)
    end

    def cleanup_workspace_availability(workflow:)
      workflow.cleanup_blocked_by_active_descendants? ? disabled(:cleanup_workspace, :workspace_in_use) : available(:cleanup_workspace)
    end

    def reenqueue_work_availability(workflow_id: nil, run_id: nil)
      run = run_id.present? ? job.runs.find_by(id: run_id) : job.runs.where(state: "queued").order(id: :desc).first
      return available(:reenqueue_work) if run&.queued? && (run.workflow&.queued? || run.workflow&.running?)

      workflow = workflow_id.present? ? job.active_runtime_workflows.find { |candidate| candidate.id == workflow_id.to_i } : job.active_runtime_workflows.last
      return disabled(:reenqueue_work, :queued_work_missing) unless workflow
      return available(:reenqueue_work) if workflow.queued? && workflow.first_step&.awaiting_run?

      disabled(:reenqueue_work, :queued_work_missing)
    end

    def resume_source_run = resumable_run

    def method_missing(name, ...)
      return hidden(name, :not_applicable) if OPERATIONS.include?(name.to_s)
      super
    end

    def respond_to_missing?(name, include_private = false) = OPERATIONS.include?(name.to_s) || super

    private

    attr_reader :job, :workflow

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
      Run.active.joins(:step).where(steps: { workflow_id: workflow.id, position: lower..upper }).exists?
    end

    def resumable_run
      @resumable_run ||= begin
        run_ids = workflow.runs.where(state: %w[failed cancelled]).select(:id)
        session_run_id = ProviderSession.where(run_id: run_ids).order(id: :desc).pick(:run_id)
        workflow.runs.find_by(id: session_run_id) if session_run_id
      end
    end

    def active_question
      @active_question ||= AgentQuestion.active.joins(:run).find_by(runs: { job_id: job.id })
    end

    def current_entity_revision
      @current_entity_revision ||= Job.where(id: job.id).pick(:entity_revision)
    end

    def resume_unavailable_problem?
      code = workflow&.problem&.code || failed_step&.latest_run&.run_failure_classification&.classification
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
