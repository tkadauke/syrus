require "mcp"

module Monitors
  module McpTools
    class MonitorDryRunTool < MCP::Tool
      extend ToolSupport

      tool_name "monitor_dry_run"

      description <<~DESC
        Run a definition against a target without saving it. The definition is validated first and refused with
        a typed reason when it is not valid. A passing dry run of exactly that definition is required before
        monitor_create or monitor_update will save it; read the result with monitor_runs (run_id) once it ends.
      DESC

      input_schema(
        properties: {
          target_id: { type: "integer", description: "Target to run against." },
          definition: { type: "object", description: "The definition: { steps: [...], teardown: [...] }." }
        },
        required: %w[target_id definition]
      )

      class << self
        def call(target_id:, definition:, server_context:)
          guarded(server_context) do |chat_session|
            operation = Operations::DryRun.new({ "target_id" => target_id, "definition" => definition }, actor: chat_session.user)
            checked = operation.check
            next refusal_response(checked.refusals) unless checked.ok?

            started = operation.execute
            next refusal_response(started.refusals) unless started.ok?

            answer(checked.value.merge(run_id: started.value.record.id, state: started.value.record.state))
          end
        end
      end
    end
  end
end
