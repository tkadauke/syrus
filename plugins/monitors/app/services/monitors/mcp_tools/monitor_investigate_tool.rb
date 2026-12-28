require "mcp"

module Monitors
  module McpTools
    class MonitorInvestigateTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_investigate"

      description <<~DESC
        Start the investigation of an open incident: one investigation-only Job that reads the whole failing run
        and reports a typed verdict with one proposed fix for the operator to accept or reject. An incident is
        investigated once, and its target must link the repository fix Jobs are filed on. Refuses with a typed
        reason (incident_not_open, investigation_already_started, target_repository_unlinked) otherwise.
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
