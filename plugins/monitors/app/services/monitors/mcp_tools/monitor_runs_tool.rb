require "mcp"

module Monitors
  module McpTools
    class MonitorRunsTool < MCP::Tool
      extend ToolSupport

      tool_name "monitor_runs"

      description <<~DESC
        Read run history. A failed run alone does not confirm a Monitor Failure.
        Use monitor_show for grouped failures.
        With monitor_id: the monitor's recent runs, newest first, with the duration of each
        step. With run_id: one run (a monitor run or a dry run) with every step's typed outcome, expected and
        actual values, timings, evidence references and teardown results. Read a dry run this way to learn
        whether it passed before saving the definition.
      DESC

      input_schema(
        properties: {
          monitor_id: { type: "integer", description: "Monitor whose history to read." },
          run_id: { type: "integer", description: "A single run to inspect, including dry runs." },
          limit: { type: "integer", minimum: 1, maximum: RunHistory::MAX_LIMIT, description: "Maximum runs of a history." },
          before_id: { type: "integer", description: "Return runs older than this run id." }
        }
      )

      class << self
        def call(server_context:, monitor_id: nil, run_id: nil, limit: nil, before_id: nil)
          guarded(server_context) do
            if run_id
              run = Run.find_by(id: run_id)
              next refusal_response([ Refusal.new(:run_not_found) ]) unless run

              next answer(RunInspection.new(run).call)
            end

            monitor = monitor_id && Monitor.includes(:target, :current_version).find_by(id: monitor_id)
            next refusal_response([ Refusal.new(:monitor_unknown, path: [ "monitor_id" ], id: monitor_id.to_s) ]) unless monitor

            answer(RunHistory.new(monitor, limit: limit || RunHistory::DEFAULT_LIMIT, before_id: before_id).call)
          end
        end
      end
    end
  end
end
