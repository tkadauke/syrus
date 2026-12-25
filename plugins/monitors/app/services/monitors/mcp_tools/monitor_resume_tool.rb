require "mcp"

module Monitors
  module McpTools
    class MonitorResumeTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_resume"

      description "Enable a disabled monitor, or one disabled step of it with step_id. Refused when there is nothing to enable."

      input_schema(
        properties: {
          monitor_id: { type: "integer", description: "Monitor to enable." },
          step_id: { type: "string", description: "Enable only this step." }
        },
        required: %w[monitor_id]
      )

      class << self
        def call(monitor_id:, server_context:, step_id: nil)
          request_change(server_context, tool: "monitor_resume", summary: "Resume monitor #{monitor_id}#{" step #{step_id}" if step_id}?",
                         arguments: { "monitor_id" => monitor_id, "step_id" => step_id }.compact)
        end
      end
    end
  end
end
