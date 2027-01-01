module Steps
  class LifecyclePropagation
    BLOCKED_REASON = "upstream_step_blocked".freeze

    def self.succeeded!(step) = new(step).succeeded!
    def self.succeeded_grade!(step) = new(step).succeeded_grade!
    def self.failed!(step) = new(step).failed!
    def self.cancelled!(step) = new(step).cancelled!
    def self.blocked!(step) = new(step).blocked!

    def initialize(step)
      @step = step
    end

    # When a Step succeeds, hand off to the dispatcher to start the next one
    # (if any). Linear chain: next_step is at most one. The dispatcher creates
    # the Run on the next Step; this propagation only signals that the current
    # Step is done.
    def succeeded!
      StepDispatcher.advance_from(step)
    end

    def succeeded_grade!
      AutoApprovalRule.for(step.workflow.job).apply_after_grader_success!(step)
    end

    # When a Step fails, the linear chain cannot advance. Mark the Workflow
    # failed, which fires Workflow cleanup and lifecycle hooks.
    def failed!
      return unless step.reload.failed?

      StepDispatcher.fail_from(step)
    end

    # When a Step is cancelled, anything queued behind it is orphaned because
    # the dispatcher advances only on success. Cascade the cancel to downstream
    # queued Steps, then cancel the Workflow if no active descendants remain.
    def cancelled!
      return unless step.reload.cancelled?

      reason = "upstream_step_cancelled"
      cancelled_steps = Step.suppress_cancel_cascade { cancel_downstream_queued_steps!(reason:) }
      log_cancellation_cascade!(cancelled_steps, reason:, code_path: "cancelled!")
      cancel_workflow_if_idle!
    end

    def blocked!
      return unless step.reload.blocked?

      reason = BLOCKED_REASON
      cancelled_steps = Step.suppress_cancel_cascade { cancel_downstream_queued_steps!(reason:) }
      log_cancellation_cascade!(cancelled_steps, reason:, code_path: "blocked!")
      block_workflow_if_idle!
    end

    private

    attr_reader :step

    def cancel_downstream_queued_steps!(reason:)
      cancelled = []
      cursor = step.next_step
      while cursor
        if cursor.may_cancel?
          cursor.cancellation_reason = reason
          cursor.details = cursor.details.to_h.merge(
            "cancelled_reason" => reason,
            "cancelled_source_step_id" => step.id,
            "cancelled_source_step_kind" => step.kind
          )
          cursor.cancel!
          cursor.save!
          cancelled << cursor
        end
        cursor = cursor.next_step
      end
      cancelled
    end

    def log_cancellation_cascade!(cancelled_steps, reason:, code_path:)
      return if cancelled_steps.empty?

      Rails.logger.info({
        event: "step_cancellation_cascade",
        workflow_id: step.workflow_id,
        source_step_id: step.id,
        source_step_kind: step.kind,
        reason: reason,
        cancelled_step_count: cancelled_steps.size,
        cancelled_step_ids: cancelled_steps.map(&:id),
        code_path: "Steps::LifecyclePropagation##{code_path}"
      }.to_json)
    end

    def cancel_workflow_if_idle!
      workflow = step.workflow
      return unless workflow.may_cancel?
      return if workflow.active_descendants?

      workflow.cancel!
      workflow.save!
    end

    def block_workflow_if_idle!
      workflow = step.workflow
      return unless workflow.may_block?
      return if workflow.active_descendants?

      workflow.block!
      workflow.save!
    end
  end
end
