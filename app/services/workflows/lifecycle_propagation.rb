module Workflows
  class LifecyclePropagation
    def self.started!(workflow) = new(workflow).started!
    def self.succeeded!(workflow) = new(workflow).succeeded!
    def self.failed!(workflow) = new(workflow).failed!
    def self.cancelled!(workflow) = new(workflow).cancelled!
    def self.blocked!(workflow) = new(workflow).blocked!
    def self.reopened!(workflow) = new(workflow).reopened!

    def initialize(workflow)
      @workflow = workflow
    end

    def started!
      workflow.started_at ||= Time.current
      unless workflow.syncing_from_terminal_work_unit
        workflow.job.clear_needs_attention!(reason: GraderLoopProgress::NO_PROGRESS_REASON)
        workflow.job.clear_needs_attention!(reason: "agent_cannot_proceed")
      end
      workflow.sync_work_unit_running!
      workflow.propagate_start_to_job!
    end

    def succeeded!
      JobClosure.lock_pending_workflows!(workflow)
      workflow.finished_at = Time.current
      workflow.sync_work_unit_terminal!("succeeded")
      JobClosure.apply_pending!(workflow)
      workflow.cleanup_workspace_after_commit!
      workflow.job.clear_needs_attention!(reason: GraderLoopProgress::NO_PROGRESS_REASON)
      workflow.propagate_succeed_to_job!
      workflow.cancel_superseded_retry_workflows!
      dispatch_hook(:after_success)
      apply_durable_chat_feedback!
    end

    def failed!
      JobClosure.lock_pending_workflows!(workflow)
      workflow.finished_at = Time.current
      workflow.sync_work_unit_terminal!("failed")
      workflow.cancel_orphan_active_runs!
      JobClosure.apply_pending!(workflow)
      workflow.propagate_fail_to_job!
      dispatch_hook(:after_fail)
      # Infrastructure workflows nobody resumes (main-branch graders) free
      # their workspace on failure. One whose retry policy resumes the failed
      # Step keeps it, as every ordinary failed workflow does: deleting it made
      # retry_available? false, so each automatic retry of a main-branch repair
      # -- even one the reconciler planned as a resume -- started a fresh
      # workflow and re-ran the whole preflight. The prune job still removes
      # it after the failed-workflow retention window.
      workflow.cleanup_workspace_after_commit! if workflow.infrastructure_workflow? && !workflow.resumes_failed_steps?
    end

    def cancelled!
      JobClosure.lock_pending_workflows!(workflow)
      workflow.finished_at = Time.current
      # Invariant: a root event exists before any cleanup runs. Direct
      # `workflow.cancel!` callers that supplied none surface as unattributed.
      Workflows::CancellationAttribution.record!(workflow, reason: workflow.artifact("cancelled_reason").presence || "unspecified")
      Workflows::CancellationAttribution.with_parent(workflow) do
        workflow.sync_work_unit_terminal!("cancelled")
        workflow.cancel_active_descendants!
        JobClosure.apply_pending!(workflow)
        workflow.propagate_cancel_to_job!
        workflow.cleanup_workspace_after_commit!
        dispatch_hook(:after_cancel)
      end
    end

    def blocked!
      JobClosure.lock_pending_workflows!(workflow)
      workflow.finished_at = Time.current
      if Workflow::TriggerKind.implemented_state_compatible?(workflow.trigger_kind)
        # Auxiliary work must give back its locks when it cannot proceed. A
        # WorkUnit has no blocked *outcome*, and a blocked unit would keep
        # holding the Job-wide lock behind an already-terminal Workflow.
        workflow.sync_work_unit_terminal!("failed")
      else
        workflow.work_unit&.block!(
          reason: "agent_cannot_proceed",
          details: workflow.artifact("cannot_proceed").to_h
        )
      end
      JobClosure.apply_pending!(workflow)
      workflow.job.set_needs_attention!(reason: "agent_cannot_proceed") unless workflow.job.closed?
      # Feedback queued "until the current run finishes" is exactly what can
      # unblock this; the run will not finish on its own, so offer it now.
      ChatPendingAction.promote_queued_for_job!(workflow.job) unless workflow.job.closed?
      workflow.cleanup_workspace_after_commit!
    end

    def reopened!
      workflow.finished_at = nil
      workflow.sync_work_unit_running!
      workflow.propagate_reopen_to_job!
    end

    private

    attr_reader :workflow

    def dispatch_hook(name)
      workflow.send(:dispatch_hook, name)
    end

    def apply_durable_chat_feedback!
      ids = Array(workflow.artifact("job_chat_feedback_ids"))
      return if ids.empty?
      return unless workflow.steps.where(kind: %w[implement respond], state: "succeeded").exists?

      workflow.job.job_chat_feedbacks.pending.where(id: ids).find_each { |feedback| feedback.apply!(workflow: workflow) }
      workflow.job.clear_needs_attention!(reason: Job::UNAPPLIED_FEEDBACK_ATTENTION_REASON) unless workflow.job.job_chat_feedbacks.pending.exists?
    end
  end
end
