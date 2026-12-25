require "mcp"

module Monitors
  module McpTools
    class MonitorInvestigateTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_investigate"

      description <<~DESC
        Start an investigation of an open incident: one investigation-only Job given the whole failing run. It reports a
        typed verdict with one proposed fix, which an operator accepts or rejects on the incident; it never makes the
        fix. An incident has at most one investigation, and a failed one is not started again.
      DESC

      input_schema(
        properties: { incident_id: { type: "integer", description: "Open incident to investigate." } },
        required: %w[incident_id]
      )

      class << self
        def call(incident_id:, server_context:)
          request_change(server_context, tool: "monitor_investigate", summary: "Investigate incident #{incident_id}?",
                         arguments: { "incident_id" => incident_id })
        end
      end
    end
  end
end
