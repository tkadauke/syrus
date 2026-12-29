require "mcp"

module Mcp::Tools
  class RebuildMergeTrainTool < MCP::Tool
    extend AdminPendingActionToolSupport
    extend TrainRepairSupport
    extend AuthorizationSupport
    singleton_class.prepend(AuthorizationSupport::ToolDispatch)

    tool_name "rebuild_merge_train"
    description "Rebuild the latest failed train from any member Job at the recorded approved PR heads. Requires confirmation."
    input_schema(
      properties: { job_id: { type: "integer" }, reason: { type: "string" } },
      required: %w[job_id reason]
    )

    def self.call(job_id:, reason:, server_context:)
      propose_repair(job_id:, reason:, server_context:, action: "rebuild_merge_train")
    end
  end
end
