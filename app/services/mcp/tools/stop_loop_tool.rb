require "mcp"

module Mcp::Tools
  class StopLoopTool < MCP::Tool
    tool_name "stop_loop"
    description "Stop a loop in the current chat when its work is complete or further iterations are not useful. Repeated calls are safe."
    input_schema(properties: { loop_id: { type: "integer" }, reason: { type: "string" } }, required: %w[loop_id])

    def self.call(loop_id:, server_context:, reason: nil)
      chat_loop = server_context.fetch(:chat_session).chat_loops.find_by(id: loop_id)
      return Mcp::Tools.invalid("loop not found in this chat") unless chat_loop
      chat_loop.stop!(reason: Mcp::Tools.utf8(reason).strip.presence || "agent_stopped")
      Mcp::Tools.success(loop: chat_loop.reload.state_payload)
    rescue ActiveRecord::RecordInvalid => e
      Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
    end
  end
end
