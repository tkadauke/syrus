require "mcp"

module Mcp::Tools
  class PauseLoopTool < MCP::Tool
    tool_name "pause_loop"
    description "Pause a loop in the current chat without discarding it. Repeated calls are safe."
    input_schema(properties: { loop_id: { type: "integer" } }, required: %w[loop_id])
    def self.call(loop_id:, server_context:) = transition(loop_id, server_context, :pause!)

    def self.transition(loop_id, server_context, action)
      chat_loop = server_context.fetch(:chat_session).chat_loops.find_by(id: loop_id)
      return Mcp::Tools.invalid("loop not found in this chat") unless chat_loop
      chat_loop.public_send(action)
      Mcp::Tools.success(loop: chat_loop.reload.state_payload)
    rescue ActiveRecord::RecordInvalid => e
      Mcp::Tools.invalid(e.record.errors.full_messages.to_sentence)
    end
  end
end
