require "mcp"

module Monitors
  module McpTools
    class MonitorShowTool < MCP::Tool
      extend ToolSupport

      tool_name "monitor_show"

      description <<~DESC
        Read one monitor: its settings, current version and definition (steps, assertions, teardown),
        confirmed failures, and the number of versions waiting for approval. Use failure_id from
        failures.open to acknowledge or investigate a group of matching confirmations.
      DESC

      input_schema(
        properties: { monitor_id: { type: "integer", description: "Monitor id." } },
        required: %w[monitor_id]
      )

      class << self
        def call(monitor_id:, server_context:)
          guarded(server_context) do
            monitor = Monitor.includes(:target, :current_version).find_by(id: monitor_id)
            next refusal_response([ Refusal.new(:monitor_unknown, path: [ "monitor_id" ], id: monitor_id.to_s) ]) unless monitor

            answer(MonitorDetail.new(monitor).call.merge(definition: monitor.definition))
          end
        end
      end
    end
  end
end
