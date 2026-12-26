require "mcp"

module Monitors
  module McpTools
    class MonitorCreateTool < MCP::Tool
      extend Syrus::Host::ProposalToolSupport
      extend WriteToolSupport

      tool_name "monitor_create"

      description <<~DESC
        Create a monitor from a definition, or from a template and one row of variables. Checked before any confirmation is offered: the definition is valid,
        its scripts type-check, variables and credentials resolve, and a passing dry run of exactly this
        definition exists (monitor_dry_run). A refused request names the typed reason; nothing is created until
        the operator confirms.
      DESC

      input_schema(
        properties: {
          name: { type: "string", description: "Unique monitor name." },
          target_id: { type: "integer", description: "Target the monitor checks." },
          definition: { type: "object", description: "The definition: { steps: [...], teardown: [...] }." },
          template_id: { type: "integer", description: "Template to instantiate instead of supplying definition." },
          variables: { type: "object", description: "One value for every variable declared by template_id." },
          settings: {
            type: "object",
            description: "interval_minutes (1-1440), after_deploy, alert_policy (investigate|alert_only), notification_channels, product_regression_handling (offer_fix|file_automatically)."
          }
        },
        required: %w[name target_id]
      )

      class << self
        def call(name:, target_id:, server_context:, definition: nil, template_id: nil, variables: nil, settings: nil)
          request_change(server_context, tool: "monitor_create", summary: "Create monitor #{name}?",
                         arguments: { "name" => name, "target_id" => target_id, "definition" => definition, "template_id" => template_id, "variables" => variables, "settings" => settings }.compact)
        end
      end
    end
  end
end
