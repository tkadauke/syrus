require "mcp"

module Monitors
  module McpTools
    class MonitorPauseTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_pause"

      description <<~DESC
        Disable a monitor, or one step of it with step_id, with a reason and an optional expiry (ISO 8601). A
        disabled step is reported as skipped, never as passed. Disabling a step without an expiry loosens the
        check and is held for operator approval.
      DESC

      input_schema(
        properties: {
          monitor_id: { type: "integer", description: "Monitor to disable." },
          step_id: { type: "string", description: "Disable only this step." },
          reason: { type: "string", description: "Why it is disabled." },
          until: { type: "string", description: "ISO 8601 time at which it turns itself back on." }
        },
        required: %w[monitor_id reason]
      )

      class << self
        def call(monitor_id:, reason:, server_context:, step_id: nil, until: nil)
          expiry = binding.local_variable_get(:until)
          request_change(server_context, tool: "monitor_pause", summary: "Pause monitor #{monitor_id}#{" step #{step_id}" if step_id}?",
                         arguments: { "monitor_id" => monitor_id, "step_id" => step_id, "reason" => reason, "until" => expiry }.compact)
        end
      end
    end
  end
end
