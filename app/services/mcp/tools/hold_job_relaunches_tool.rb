require "mcp"

module Mcp::Tools
  class HoldJobRelaunchesTool < MCP::Tool
    extend AdminPendingActionToolSupport
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "hold_job_relaunches"
    description "Pause scheduled retries and queued relaunches until an operator unpauses the Job. Keeps dependencies and running work intact. Requires confirmation."
    input_schema(
      properties: {
        job_id: { type: "integer" },
        reason: { type: "string", description: "Why automatic relaunches should stop." }
      },
      required: %w[job_id reason]
    )

    def self.call(job_id:, reason:, server_context:)
      chat_session = server_context.fetch(:chat_session)
      user = chat_session.user
      job = find_job!(job_id)
      return Mcp::Tools.invalid("Job unavailable") unless JobPolicy.new(user, job).manage_execution?

      availability = Repairs::Availability.new(job)
      entry = availability.hold
      return Mcp::Tools.invalid(entry.message) unless entry.available?

      create_pending_admin_action(
        server_context:, chat_session:, action: "hold_job_relaunches", reason: reason.to_s.strip,
        payload: { "job_id" => job.id, "reason_code" => availability.hold_reason,
                   "release_condition" => Repairs::JobOperation::RELEASE_CONDITION },
        message: I18n.t("repairs.hold.label", job: job.slug)
      )
    end
  end
end
