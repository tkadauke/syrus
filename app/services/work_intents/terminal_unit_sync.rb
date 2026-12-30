module WorkIntents
  class TerminalUnitSync
    ACTIVE_UNIT_STATES = %w[queued blocked running].freeze
    SUPERSEDING_CANCEL_REASONS = [
      Workflow::SUPERSEDED_BY_NEWER_WORKFLOW_REASON,
      Workflow::SUPERSEDED_BY_REBASE_REASON,
      Workflow::STACK_REBASE_DEFERRED_REASON,
      Workflow::SUPERSEDED_BY_STATE_REPAIR_REASON,
      WorkUnits::Gates::CiRepairSafety::SUPERSEDED_BASE_REASON,
      WorkUnits::WorkflowCancellation::OPERATOR_STALE_WORK_REASON,
      "operator_cancelled",
      "job_approved",
      # The work itself is over: nothing relaunches the intent, so leaving it
      # requested stranded it (87 such intents in production).
      JobClosure::CANCELLED_REASON,
      "terminal_parent_work_unit",
      RetryJobs::Modes::Implementation::AGENT_BLOCKED_RETIRED_REASON
    ].freeze

    def self.call(work_unit) = new(work_unit).call

    def initialize(work_unit)
      @work_unit = work_unit
    end

    def call
      return unless work_unit&.terminal?

      intent = work_unit.work_intent
      return unless intent&.requested? || intent&.waiting?
      return if active_sibling_unit?(intent)

      if work_unit.succeeded?
        intent.satisfy!
      elsif work_unit.failed?
        intent.fail!
      elsif cancelled_by_superseding_work?(work_unit) || cancelled_after_job_closed?(work_unit, intent)
        intent.cancel!
      end
    end

    private

    attr_reader :work_unit

    def cancelled_by_superseding_work?(unit)
      unit.cancelled? && unit.preemption_reason.in?(SUPERSEDING_CANCEL_REASONS)
    end

    # Job#cancel_stale_work_intents_after_close leaves an intent whose unit is
    # still active to that unit. Once the last unit ends, nothing relaunches
    # work on a closed Job, so a cancellation ends the intent whatever its
    # reason -- including reasons that otherwise keep it for a relaunch.
    def cancelled_after_job_closed?(unit, intent)
      unit.cancelled? && intent.scope_type == "job" && Job.where(id: intent.scope_id, state: "closed").exists?
    end

    def active_sibling_unit?(intent)
      intent.work_units
        .where(state: ACTIVE_UNIT_STATES)
        .where.not(id: work_unit.id)
        .exists?
    end
  end
end
