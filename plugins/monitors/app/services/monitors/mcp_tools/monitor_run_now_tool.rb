require "mcp"

module Monitors
  module McpTools
    class MonitorRunNowTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_run_now"

      description "Start a run of a monitor outside its schedule. Refused, naming the run in the way, when a run of it is already in flight."

      input_schema(
        properties: { monitor_id: { type: "integer", description: "Monitor to run." } },
        required: %w[monitor_id]
      )

      class << self
        def call(monitor_id:, server_context:)
          request_change(server_context, tool: "monitor_run_now", summary: "Run monitor #{monitor_id} now?",
                         arguments: { "monitor_id" => monitor_id })
        end
      end
    end
  end
end
