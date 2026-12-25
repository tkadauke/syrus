require "mcp"

module Monitors
  module McpTools
    class MonitorUpdateTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_update"

      description <<~DESC
        Save a new version of a monitor and/or change its settings. Checked before any confirmation is offered,
        exactly as the editor checks it, including a passing dry run of the new definition. A change that
        loosens a check (removes an assertion or step, widens a deadline or latency budget, relaxes a
        comparison, disables a step without an expiry) is saved as a pending version that needs operator
        approval; the answer says held_for_approval.
      DESC

      input_schema(
        properties: {
          monitor_id: { type: "integer", description: "Monitor to change." },
          definition: { type: "object", description: "The complete new definition. Omit to change settings only." },
          settings: { type: "object", description: "interval_minutes, after_deploy, alert_policy, notification_channels, product_regression_handling." }
        },
        required: %w[monitor_id]
      )

      class << self
        def call(monitor_id:, server_context:, definition: nil, settings: nil)
          request_change(server_context, tool: "monitor_update", summary: "Update monitor #{monitor_id}?",
                         arguments: { "monitor_id" => monitor_id, "definition" => definition, "settings" => settings }.compact)
        end
      end
    end
  end
end
