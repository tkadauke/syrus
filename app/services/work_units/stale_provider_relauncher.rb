module WorkUnits
  class StaleProviderRelauncher
    PREEMPTION_REASON = "provider_changed".freeze
    RELAUNCH_GUARD_ARTIFACT = "provider_relaunch_guard".freeze
    MAX_RELAUNCHES_PER_INTENT = 2

    def self.stale?(work_unit) = new(work_unit).stale?
    def self.release!(work_unit) = new(work_unit).release!

    def self.release_for_intent!(intent)
      intent.work_units
        .where(state: WorkIntents::TerminalUnitSync::ACTIVE_UNIT_STATES)
        .includes(workflow: :job)
        .find_each
        .select { |unit| stale?(unit) }
        .each { |unit| release!(unit) }
    end

    def self.release_for_job!(job)
      WorkUnit
        .joins(:work_unit_members)
        .where(work_unit_members: { job_id: job.id })
        .where(state: WorkIntents::TerminalUnitSync::ACTIVE_UNIT_STATES)
        .includes(workflow: :job)
        .find_each
        .select { |unit| stale?(unit) }
        .each { |unit| release!(unit) }
    end

    def initialize(work_unit)
      @work_unit = work_unit
    end

    def stale?
      return false unless work_unit&.blocked?
      return false unless work_unit.blocked_reason == WorkUnits::Gates::ProviderAvailability::REASON
      return false unless workflow&.job
      return false unless desired_provider.present?
      return false if workflow.agent_provider == desired_provider

      safe_to_replace?
    end

    def release!
      provider_before_release = desired_provider
      return false unless stale?
      return false unless stable_provider_decision?(provider_before_release)

      released = false
      WorkIntent.transaction do
        Lineage.lock!(workflow)
        intent = work_unit.work_intent.reload(lock: true)
        next unless claim_provider_decision!(intent, provider_before_release)

        WorkUnits::WorkflowCancellation.cancel!(
          workflow,
          reason: PREEMPTION_REASON,
          cause: { kind: "provider_rerouting", initiator_class: "system", control_path: "stale_provider_relauncher#release!",
                   source: { "workflow_id" => workflow.id, "work_unit_id" => work_unit.id } },
          artifacts: {
            "cancelled_reason" => Workflow::SUPERSEDED_BY_NEWER_WORKFLOW_REASON,
            "provider_relaunch" => {
              "previous_provider" => workflow.agent_provider,
              "desired_provider" => provider_before_release,
              "work_unit_id" => work_unit.id,
              "work_intent_id" => work_unit.work_intent_id
            }
          },
          by_work_unit: nil
        )
        released = true
      end
      released
    end

    # The provider a replacement workflow would get: the Job's default after
    # routing rules and availability failover, as Workflows::Base resolves it
    # at creation. Comparing against the raw default instead made a workflow
    # a routing rule had moved off that default look stale forever; each
    # replacement was routed the same way and was cancelled a minute later.
    def desired_provider
      return @desired_provider if defined?(@desired_provider)

      job = Job.find_by(id: workflow.job_id)
      default_provider = job&.workflow_agent_provider.presence
      @desired_provider = default_provider && (routed_provider(job, default_provider) || default_provider)
    end

    private

    attr_reader :work_unit

    def stable_provider_decision?(expected_provider)
      remove_instance_variable(:@desired_provider) if defined?(@desired_provider)
      desired_provider == expected_provider
    end

    def claim_provider_decision!(intent, provider)
      guard = intent.payload_artifacts.to_h[RELAUNCH_GUARD_ARTIFACT].to_h
      return false if guard["last_desired_provider"] == provider

      relaunch_count = guard.fetch("relaunch_count", 0).to_i
      return false if relaunch_count >= MAX_RELAUNCHES_PER_INTENT

      intent.update!(
        payload_artifacts: intent.payload_artifacts.to_h.merge(
          RELAUNCH_GUARD_ARTIFACT => {
            "last_desired_provider" => provider,
            "relaunch_count" => relaunch_count + 1,
            "recorded_at" => Time.current.iso8601
          }
        )
      )
      true
    end

    def workflow
      @workflow ||= work_unit.workflow
    end

    # No workflow: argument, so the selector records nothing on the workflow
    # being judged. A hold has no candidate; a replacement then keeps the
    # default, so the caller falls back to it.
    def routed_provider(job, default_provider)
      ProviderRouting::AvailabilitySelector.call(
        job: job,
        task_key: workflow.trigger_kind,
        workflow_trigger_kind: workflow.trigger_kind,
        original_candidate: ProviderRouting::AvailabilitySelector.candidate(provider: default_provider)
      )&.candidate&.provider.presence
    end

    def safe_to_replace?
      return true if workflow.queued?

      workflow.running? && no_active_descendants?
    end

    def no_active_descendants?
      !workflow.steps.where(state: %w[running failed]).exists? &&
        !workflow.runs.where(state: %w[running failed]).exists?
    end
  end
end
