module RetryJobs
  module Modes
    class RetryFromSource < FailedStep
      def recovery_action = "retry_from_source"

      private

      def availability_operation = :retry_from_source

      def source_workflow
        return super if source_workflow_id.present?

        latest = job.workflows.reorder(id: :desc).first
        latest if latest&.failed?
      end

      def workspace_refusal(workflow, _step)
        entry = Repairs::Availability.new(job, workflow:).retry_from_source
        entry.message unless entry.available?
      end
    end
  end
end
