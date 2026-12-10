require "mcp"

module Mcp::Tools
  class ListLoopsTool < MCP::Tool
    tool_name "list_loops"
    description "List current and historical loops for this chat."
    input_schema(properties: {})

    def self.call(server_context:)
      loops = server_context.fetch(:chat_session).chat_loops.newest_first.limit(100).map(&:state_payload)
      Mcp::Tools.success(loops: loops)
    end
  end
end
