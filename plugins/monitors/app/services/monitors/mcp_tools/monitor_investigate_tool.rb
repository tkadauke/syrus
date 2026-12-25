require "mcp"

module Monitors
  module McpTools
    class MonitorInvestigateTool < MCP::Tool
      extend ToolSupport

      tool_name "monitor_investigate"

      description <<~DESC
        Start an investigation for an open incident. Investigations are not available yet, so this refuses with
        the typed reason investigation_unavailable once the incident is known to be open.
      DESC

      input_schema(
        properties: { incident_id: { type: "integer", description: "Open incident to investigate." } },
        required: %w[incident_id]
      )

      class << self
        def call(incident_id:, server_context:)
          guarded(server_context) do |chat_session|
            outcome = Operations::Investigate.new({ "incident_id" => incident_id }, actor: chat_session.user).check
            refusal_response(outcome.refusals)
          end
        end
      end
    end
  end
end
