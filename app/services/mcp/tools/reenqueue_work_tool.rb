require "mcp"

module Mcp::Tools
  class ReenqueueWorkTool < MCP::Tool
    extend AdminPendingActionToolSupport

    tool_name "reenqueue_work"
    description <<~DESC
      Request re-enqueue of an existing queued Run, or start the first Step of
      an active queued Workflow that has no Runs -- or whose first Step was
      reopened after a Run that failed before starting and is still waiting
      for a replacement. The Job may be in any state,
      but the selected Workflow must be queued/running and the selected Run must
      be queued; this never creates a Job or Workflow. The call creates a pending
      action. Confirmation revalidates those predicates, then either re-enqueues
      the same Run directly to its worker queue or starts the existing Workflow
      through its WorkUnit and normal admission control. It creates no WorkUnit.
    DESC

    input_schema(
      properties: {
        job_id: { type: "integer", description: "Syrus Job id." },
        workflow_id: { type: "integer", description: "Optional Workflow id under this Job." },
        run_id: { type: "integer", description: "Optional queued Run id under this Job." },
        reason: { type: "string", description: "Operator-facing audit reason for re-enqueue." }
      },
      required: %w[job_id reason]
    )

    class << self
      def call(job_id:, reason:, server_context:, workflow_id: nil, run_id: nil)
        chat_session = require_admin(server_context)
        return chat_session if chat_session.is_a?(MCP::Tool::Response)

        job_id = integer_param(job_id, "job_id")
        return job_id if job_id.is_a?(MCP::Tool::Response)
        job = Job.find_by(id: job_id)
        return Mcp::Tools.invalid("job not found: #{job_id}") unless job

        payload = {
          "job_id" => job.id,
          "workflow_id" => workflow_id,
          "run_id" => run_id
        }
        PendingActions::ApiInvocation.new(
          action_key: "reenqueue_work", payload: payload, reason: reason,
          user: chat_session.user, repository: job.repository
        ).validate!

        create_pending_admin_action(
          server_context: server_context,
          chat_session: chat_session,
          action: "reenqueue_work",
          payload: payload,
          reason: reason,
          message: "Re-enqueue work for #{job.slug}?"
        )
      rescue ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
      end
    end
  end
end
