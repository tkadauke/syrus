require "mcp"

module Monitors
  module McpTools
    class MonitorInvestigateTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_investigate"

      description <<~DESC
        Start the investigation of an open confirmed failure: one investigation-only Job that reads the whole failing run
        and reports a typed verdict with one proposed fix for the operator to accept or reject. A failure is
        investigated once, and its target must link the repository fix Jobs are filed on. Refuses with a typed
        reason (incident_not_open, investigation_already_started, target_repository_unlinked) otherwise.
      DESC

      input_schema(
        properties: {
          failure_id: { type: "integer", description: "Open confirmed monitor failure to investigate." },
          incident_id: { type: "integer", description: "Legacy alias for failure_id. Supply the same ID if using both." }
        },
        anyOf: [ { required: %w[failure_id] }, { required: %w[incident_id] } ]
      )

      class << self
        def call(server_context:, failure_id: nil, incident_id: nil)
          ids = { "failure_id" => failure_id, "incident_id" => incident_id }.compact
          summary = I18n.t("monitors.confirm.investigate", id: failure_id || incident_id)
          request_change(server_context, tool: "monitor_investigate", summary: summary, arguments: ids)
        end
      end
    end
  end
end
