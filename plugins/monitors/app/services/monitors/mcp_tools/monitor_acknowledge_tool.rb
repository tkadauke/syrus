require "mcp"

module Monitors
  module McpTools
    class MonitorAcknowledgeTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_acknowledge"

      description "Mark an open incident as known, with a reason. An incident can be acknowledged once; it stays open until its monitor passes twice in a row."

      input_schema(
        properties: {
          incident_id: { type: "integer", description: "Open incident to acknowledge." },
          reason: { type: "string", description: "Why it is known." }
        },
        required: %w[incident_id reason]
      )

      class << self
        def call(incident_id:, reason:, server_context:)
          request_change(server_context, tool: "monitor_acknowledge", summary: "Acknowledge incident #{incident_id}?",
                         arguments: { "incident_id" => incident_id, "reason" => reason })
        end
      end
    end
  end
end
