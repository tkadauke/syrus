module WorkUnits
  class DeferredPhaseResume
    Result = Data.define(:workflow, :run, :work_unit, :status, :reason) do
      def started? = status == "started"
      def blocked? = status == "blocked"
    end

    def self.call(workflow_id, step_id = nil)
      workflow = Workflow.find_by(id: workflow_id)
      return Result.new(workflow: nil, run: nil, work_unit: nil, status: "missing", reason: nil) unless workflow

      new(workflow, step_id: step_id).call
    end

    def initialize(workflow, step_id: nil)
      @workflow = workflow
      @step_id = step_id
    end

    def call
      return result("terminal") unless workflow.queued? || workflow.running?
      begin
        reactivate_terminal_unit_for_active_workflow!
      rescue WorkUnits::Launcher::LockConflict
        # Another unit holds a lock this Workflow needs. That is a wait like
        # any other gate, and it needs its own recheck: the admission job
        # retries only database lock errors.
        WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: StepDispatcher::START_BLOCKED_BACKOFF, priority: workflow.solid_queue_priority)
        return result("blocked", reason: RetryFailedStepEnqueuer::ACTIVE_WORK_LOCK_ERROR)
      end
      return result("unowned") unless work_unit&.active?

      step = target_step
      return result("no_step") unless step&.queued?
      return result("run_exists") unless step.awaiting_run?
      return result("blocked", reason: StepDispatcher::PROVIDER_ROUTING_HOLD_REASON) unless ProviderRouting::HoldReevaluator.call(workflow: workflow, step: step)
      revive_cancelled_tail_after!(step)

      prior_block_reason = WorkUnits::StartBlock.for(workflow).reason
      gate_result = WorkUnits::Scheduler.evaluate!(work_unit, step: step)
      if gate_result.blocked?
        WorkUnits::Launcher.schedule_blocked_recheck!(workflow, gate_result)
        return result("blocked", reason: gate_result.reason)
      end
      StepDispatcher.clear_start_blocked!(workflow.reload, prior_block_reason) if prior_block_reason.present?

      before_run_ids = step.runs.pluck(:id)
      StepDispatcher.resume_deferred_phase(workflow.id, step.id, check_phase_admission: false)
      run = step.runs.where.not(id: before_run_ids).order(:id).last

      Result.new(workflow: workflow, run: run, work_unit: work_unit, status: run ? "started" : "not_ready", reason: nil)
    end

    private

    attr_reader :workflow, :step_id

    def work_unit
      @work_unit ||= workflow.work_unit
    end

    def reactivate_terminal_unit_for_active_workflow!
      return unless workflow.running?
      return unless work_unit&.terminal?

      work_unit.mark_running!
    end

    def revive_cancelled_tail_after!(step)
      cursor = step.next_step
      while cursor
        if terminal_workflow_cleanup_cancellation?(cursor) && cursor.runs.none?
          cursor.update_columns(
            state: "queued",
            started_at: nil,
            finished_at: nil,
            cancellation_reason: nil,
            details: cursor.details.to_h.except(*Step::CANCELLATION_DETAIL_KEYS),
            updated_at: Time.current
          )
        end
        cursor = cursor.next_step
      end
    end

    def terminal_workflow_cleanup_cancellation?(step)
      step.cancelled? &&
        !step.superseded_retry_until_failure? &&
        step.details.to_h["cancelled_by"] == "terminal_workflow_cleanup" &&
        step.details.to_h["cancelled_workflow_id"] == workflow.id
    end

    def target_step
      @target_step ||= if step_id
        workflow.steps.find_by(id: step_id)
      else
        StepDispatcher.next_queued_step_without_run(workflow)
      end
    end

    def result(status, reason: nil)
      Result.new(workflow: workflow, run: nil, work_unit: work_unit, status: status, reason: reason)
    end
  end
end
