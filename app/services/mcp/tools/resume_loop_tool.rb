require "mcp"

module Mcp::Tools
  class ResumeLoopTool < MCP::Tool
    tool_name "resume_loop"
    description "Resume a paused loop in the current chat. Repeated calls are safe."
    input_schema(properties: { loop_id: { type: "integer" } }, required: %w[loop_id])
    def self.call(loop_id:, server_context:) = PauseLoopTool.transition(loop_id, server_context, :resume!)
  end
end
