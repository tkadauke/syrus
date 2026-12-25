require "mcp"

module Monitors
  module McpTools
    class MonitorTargetsTool < MCP::Tool
      extend ToolSupport

      tool_name "monitor_targets"

      description <<~DESC
        Read targets: name, base URL, allowed hosts, credential names (never their values), revision source and
        how many monitors use each.
      DESC

      input_schema(properties: {})

      class << self
        def call(server_context:)
          guarded(server_context) { answer(targets: TargetView.all) }
        end
      end
    end
  end
end
