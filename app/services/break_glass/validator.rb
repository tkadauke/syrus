module BreakGlass
  # Read the complete Job graph, including historical terminal workflows and
  # shared ownership. A normal reconciler sweep samples only actionable rows.
  class Validator
    def initialize(job)
      @job = job
      @workflows = job.workflows.includes(:steps).to_a
      members = WorkUnitMember.where(job_id: job.id).select(:work_unit_id)
      @units = WorkUnit.where(scope_type: "job", scope_id: job.id).or(WorkUnit.where(id: members))
        .or(WorkUnit.where(workflow_id: @workflows.map(&:id))).includes(:work_unit_locks, :workflow).to_a
    end

    def violations
      failures = []
      active = workflows.reject(&:terminal?)
      checker = WorkEngine::Reconciler.new(source: "break_glass", job_id: job.id)
      failures << :legal_job_workflow_pairs unless checker.legal_active_workflows?(job, active)
      failures << :running_holds_locks unless units.all?(&:holds_runtime_locks?)
      cleanup = stale_descendants?
      failures << :diagnose_reconcile if cleanup || stale_ownership? || stale_runs?
      failures << :terminal_cleanup if cleanup
      failures << :review_head_barrier unless reviewed?
      failures << :terminal_job_active_work if job.closed? && (active.any? || active_work?)
      failures
    end

    private

    attr_reader :job, :workflows, :units

    def stale_ownership?
      units.any? do |unit|
        next unit.work_unit_locks.any?(&:active?) if unit.terminal?

        workflow = unit.workflow
        next false unless workflow&.terminal?

        !workflow.blocked? || Workflow::TriggerKind.implemented_state_compatible?(workflow.trigger_kind)
      end
    end

    def active_step_ids
      @active_step_ids ||= Run.active.where(step_id: Step.where(workflow_id: workflows.map(&:id)).select(:id)).pluck(:step_id).to_set
    end

    # Match Workflow#stale_terminal_steps, including the retryable queued
    # tail and the exception for publication steps whose Run already failed.
    def stale_descendants?
      failed_publications = workflows.select(&:failed?).flat_map do |workflow|
        kinds = workflow.work_definition.review_publication_step_kinds
        workflow.steps.filter_map { |step| step.id if step.queued? && kinds.include?(step.kind) }
      end
      return true if failed_publications.any? && Run.exists?(step_id: failed_publications, state: "failed")

      workflows.any? do |workflow|
        workflow.terminal? && workflow.steps.any? do |step|
          active_step_ids.include?(step.id) || step.running? || (step.queued? && !workflow.failed?)
        end
      end
    end

    def stale_runs?
      workflows.any? { |workflow| workflow.steps.any? { |step| step.terminal? && active_step_ids.include?(step.id) } }
    end

    def reviewed?
      workflows.all? do |workflow|
        workflow.steps.all? do |step|
          next true unless step.running? || active_step_ids.include?(step.id)

          Workflows::ImmutableReviewHeadBarrier.satisfied_for?(step)
        end
      end
    end

    def active_work?
      units.any?(&:active?) || job.runs.active.exists? ||
        workflows.any? { |w| w.steps.any? { |step| !step.terminal? } } ||
        WorkIntent.where(scope_type: "job", scope_id: job.id, state: %w[requested waiting]).exists?
    end
  end
end
