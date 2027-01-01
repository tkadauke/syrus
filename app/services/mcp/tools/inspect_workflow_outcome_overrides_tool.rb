require "mcp"

module Mcp::Tools
  class InspectWorkflowOutcomeOverridesTool < MCP::Tool
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "inspect_workflow_outcome_overrides"
    description <<~DESC
      Use when asked to override a failed review or grader, including a required
      reviewer that never submitted or whose evidence could not be captured.
      Inspect candidates, consequences and reasons a review cannot be skipped.
      Diagnose and try to fix the cause first. After operator agreement, pass the
      selected fingerprint_digest to request_workflow_outcome_override.
    DESC
    input_schema(properties: { job_id: { type: "integer", description: "Syrus Job id." } }, required: %w[job_id])

    class << self
      include JobLifecycleToolSupport

      def call(job_id:, server_context:)
        job = find_job!(job_id)
        Mcp::Tools.success(job_id: job.id, **WorkflowOutcomeOverrides::CandidateResolver.new(job).inspection)
      end
    end
  end
end
