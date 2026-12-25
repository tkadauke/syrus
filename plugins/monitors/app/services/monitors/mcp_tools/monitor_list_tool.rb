require "mcp"

module Monitors
  module McpTools
    class MonitorListTool < MCP::Tool
      extend ToolSupport

      tool_name "monitor_list"

      description <<~DESC
        List monitors with their state (passing, failing, flaky, disabled), last run, 30-day pass rate and
        interval. Optionally narrow by a name fragment or a state.
      DESC

      input_schema(
        properties: {
          query: { type: "string", description: "Only monitors whose name contains this text." },
          state: { type: "string", enum: MonitorSummaries::STATES, description: "Only monitors in this state." },
          limit: { type: "integer", minimum: 1, maximum: 100, description: "Maximum monitors to return. Defaults to 50." }
        }
      )

      class << self
        def call(server_context:, query: nil, state: nil, limit: nil)
          guarded(server_context) do
            scope = Monitor.all
            scope = scope.where("name LIKE ?", "%#{Monitor.sanitize_sql_like(query.to_s)}%") if query.present?
            rows = MonitorList.new(scope: scope).call
            rows = rows.select { |row| row[:state].to_s == state.to_s } if state.present?
            capped = rows.first(limit.to_i.clamp(1, 100).then { |value| limit.nil? ? 50 : value })
            answer(monitors: capped, total: rows.size)
          end
        end
      end
    end
  end
end
