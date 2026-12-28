module PendingActions
  class CancelStaleWork < Base
    action_key "cancel_stale_work"
    availability_operation :release_lock

    def perform
      job = repair_action_job
      cancelled = nil
      # Announced before the transaction: a progress write is a write to the
      # pending action, and one made inside this transaction is undone if it
      # rolls back.
      progress!("Cancelling stale active work for #{job.slug}...")
      ApplicationRecord.transaction do
        job.lock!
        eligibility = begin
          RepairPreflight.cancel_stale_work(job: job, workflow_ids: workflow_ids, run_ids: run_ids)
        rescue ArgumentError => error
          raise PreconditionMoot.new(error.message, reason_code: "stale_work_targets_changed")
        end
        unless eligibility.eligible?
          raise PreconditionMoot.new(
            eligibility.blocking_preconditions.join("; "),
            reason_code: "stale_work_targets_changed"
          )
        end
        cancelled = cancel_work!(job)
      end
      if payload.fetch("reconcile", true)
        progress!("Reconciling #{job.slug} after cancellation...")
        WorkEngine::Reconciler.call_locked!(source: "operator:cancel_stale_work", job_id: job.id, execute_repairs: true)
      end
      progress!("Recording repair audit...")
      audit!(
        "cancelled stale work workflows=#{cancelled[:workflows].inspect} runs=#{cancelled[:runs].inspect}",
        run: job.runs.reorder(created_at: :desc, id: :desc).first
      )
      job.reload
    end

    def execution_label
      "Cancelling stale work..."
    end

    def validate_payload(errors)
      errors.add(:payload, "job_id is required") unless payload["job_id"].present?
      errors.add(:reason, "is required") if reason.blank?
      workflow_ids.each do |workflow_id|
        errors.add(:payload, "workflow_ids must contain integers") unless Integer(workflow_id, exception: false)
      end
      run_ids.each do |run_id|
        errors.add(:payload, "run_ids must contain integers") unless Integer(run_id, exception: false)
      end
      validate_eligibility(errors)
    end

    def action_detail
      "job_id: #{payload["job_id"]}, workflow_ids: #{workflow_ids.inspect}, run_ids: #{run_ids.inspect}"
    end

    def presentation_label
      "Cancel stale work for #{presentation_job_slug}"
    end

    def presentation_detail
      [
        workflow_ids.presence&.then { |ids| "Workflows: #{ids.join(", ")}" },
        run_ids.presence&.then { |ids| "Runs: #{ids.join(", ")}" }
      ].compact.join("\n").presence
    end

    repairs_job!

    private

    def cancel_work!(job)
      cancelled = { workflows: [], runs: [] }
      runs = target_runs(job)
      workflows = target_workflows(job)
      ApplicationRecord.transaction do
        # Every target's subtree first, top down (NY40): Runs are cancelled
        # before their Workflows, whose cleanup writes the other Steps.
        Lineage.lock_active_work!(job, workflows: (workflows + runs.map(&:workflow)).compact.uniq)
        runs.each do |run|
          StateTransition.with_source("reconciler") do
            run.cancel!
            run.save!
          end
          cancelled[:runs] << run.id
        end

        workflows.each do |workflow|
          StateTransition.with_source("reconciler") do
            WorkUnits::WorkflowCancellation.cancel!(
              workflow,
              reason: WorkUnits::WorkflowCancellation::OPERATOR_STALE_WORK_REASON,
              cause: job.operator_cancellation_cause(
                "pending_action#cancel_stale_work",
                "pending_action_id" => @action&.id,
                "job_id" => job.id, "workflow_id" => workflow.id
              ),
              artifacts: {
                "cancelled_reason" => WorkUnits::WorkflowCancellation::OPERATOR_STALE_WORK_REASON,
                "cancelled_by_operator_repair_at" => Time.current.iso8601,
                "operator_repair_reason" => reason
              }
            )
          end
          cancelled[:workflows] << workflow.id
        end
      end
      cancelled
    end

    def target_workflows(job)
      active_workflows = job.active_runtime_workflows
      ids = workflow_ids.map { |id| Integer(id, exception: false) }.compact
      return active_workflows if ids.empty?

      records = active_workflows.select { |workflow| ids.include?(workflow.id) }
      missing = ids - records.map(&:id)
      raise ArgumentError, "Workflow ids are not active work for #{job.slug}: #{missing.join(", ")}" if missing.any?

      records
    end

    def target_runs(job)
      scope = job.runs.active
      ids = run_ids.map { |id| Integer(id, exception: false) }.compact
      return scope.to_a if ids.empty?

      records = scope.where(id: ids).to_a
      missing = ids - records.map(&:id)
      raise ArgumentError, "Run ids are not active work for #{job.slug}: #{missing.map { |id| "RUN-#{id}" }.join(", ")}" if missing.any?

      records
    end

    def workflow_ids = Array(payload["workflow_ids"]).compact
    def run_ids = Array(payload["run_ids"]).compact

    def validate_eligibility(errors)
      return unless action.new_record? && payload["job_id"].present?
      job = repair_action_job_or_nil
      return unless job
      eligibility = RepairPreflight.cancel_stale_work(job: job, workflow_ids: workflow_ids, run_ids: run_ids)
      errors.add(:payload, eligibility.blocking_preconditions.join("; ")) unless eligibility.eligible?
    rescue ArgumentError => e
      errors.add(:payload, e.message)
    end
  end
end
