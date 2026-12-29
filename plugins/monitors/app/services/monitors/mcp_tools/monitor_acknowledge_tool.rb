require "mcp"

module Monitors
  module McpTools
    class MonitorAcknowledgeTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_acknowledge"

      description "Mark an open confirmed failure as known, with a reason. A failure can be acknowledged once; it stays open until its monitor passes twice in a row."

      input_schema(
        properties: {
          failure_id: { type: "integer", description: "Open confirmed monitor failure to acknowledge." },
          incident_id: { type: "integer", description: "Legacy alias for failure_id. Supply the same ID if using both." },
          reason: { type: "string", description: "Why it is known." }
        },
        required: %w[reason],
        anyOf: [ { required: %w[failure_id] }, { required: %w[incident_id] } ]
      )

      class << self
        def call(reason:, server_context:, failure_id: nil, incident_id: nil)
          ids = { "failure_id" => failure_id, "incident_id" => incident_id }.compact
          summary = I18n.t("monitors.confirm.acknowledge", id: failure_id || incident_id)
          request_change(server_context, tool: "monitor_acknowledge", summary: summary, arguments: ids.merge("reason" => reason))
        end
      end
    end
  end
end
