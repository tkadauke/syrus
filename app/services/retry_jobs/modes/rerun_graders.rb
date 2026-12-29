module RetryJobs
  module Modes
    class RerunGraders < Mode
      def recovery_action = "rerun_graders"

      def preflight
        workflow = source_workflow
        return failure(I18n.t("repairs.availability.no_failed_workflow")) unless workflow

        checks = Repairs::Availability.new(job, workflow:)
        entry = checks.rerun_graders
        return failure(entry.message) unless entry.available?

        batch = checks.grader_rerun
        success("source_workflow_id" => workflow.id, "source_snapshot_id" => batch.snapshot.id,
          "grader_step_ids" => batch.shards.map(&:id))
      end

      def execute(plan: nil)
        workflow = source_workflow
        return refused(:no_failed_workflow) unless workflow

        checks = Repairs::Availability.new(job, workflow:)
        entry = checks.rerun_graders
        return refused(entry.reason_code) unless entry.available?

        batch = checks.grader_rerun
        WorkflowSourceSnapshots::RerunPublisher.ensure!(snapshot: batch.snapshot, run: batch.shards.first.latest_run)
        RetryFailedStepEnqueuer.call(workflow:, availability_operation: :rerun_graders, verified_batch: batch.identity)
      rescue WorkflowSourceSnapshots::InfrastructureStateError
        refused(:source_unavailable)
      end

      private

      def refused(code)
        RetryFailedStepEnqueuer::Result.new(run: nil, workflow: nil, step: nil, reason_code: code.to_s,
          error: I18n.t("repairs.availability.#{code}", default: I18n.t("repairs.availability.unavailable")))
      end
    end
  end
end
