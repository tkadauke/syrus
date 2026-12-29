require "mcp"

module Mcp::Tools
  class EjectTrainMemberTool < MCP::Tool
    extend AdminPendingActionToolSupport
    extend TrainRepairSupport
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "eject_train_member"
    description "Defer the Job named by a failed train conflict and rebuild without it. Delays landing of this Job. Requires confirmation."
    input_schema(
      properties: { job_id: { type: "integer" }, reason: { type: "string" } },
      required: %w[job_id reason]
    )

    def self.call(job_id:, reason:, server_context:)
      propose_repair(job_id:, reason:, server_context:, action: "eject_train_member", eject: job_id)
    end
  end
end
