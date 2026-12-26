require "mcp"

module Monitors
  # The monitor tools a chat agent can reach. Monitors are instance
  # configuration, so the tools are offered to administrators only.
  #
  # Investigation agents get the same tools with the investigations work; until
  # then monitor_investigate refuses with a typed reason.
  class ChatToolSet
    include Syrus::Host::ChatMcpToolSet

    TOOL_CLASSES = [
      McpTools::MonitorListTool,
      McpTools::MonitorShowTool,
      McpTools::MonitorRunsTool,
      McpTools::MonitorTargetsTool,
      McpTools::MonitorDryRunTool,
      McpTools::MonitorCreateTool,
      McpTools::MonitorUpdateTool,
      McpTools::MonitorPauseTool,
      McpTools::MonitorResumeTool,
      McpTools::MonitorRunNowTool,
      McpTools::MonitorAcknowledgeTool,
      McpTools::MonitorInvestigateTool
    ].freeze

    DESCRIPTORS = {
      "monitor_list" => "monitors/list@v1",
      "monitor_show" => "monitors/show@v1",
      "monitor_runs" => "monitors/runs@v1",
      "monitor_targets" => "monitors/targets@v1",
      "monitor_dry_run" => "monitors/dry_run@v1",
      "monitor_create" => "monitors/create@v1",
      "monitor_update" => "monitors/update@v1",
      "monitor_pause" => "monitors/pause@v1",
      "monitor_resume" => "monitors/resume@v1",
      "monitor_run_now" => "monitors/run_now@v1",
      "monitor_acknowledge" => "monitors/acknowledge@v1",
      "monitor_investigate" => "monitors/investigate@v1"
    }.freeze

    def self.available_for?(chat_session, tier:)
      return false unless Monitors.enabled?
      return false unless chat_session&.user&.admin?

      tier.to_sym == :deferred
    end

    def self.tool_definitions(tier:)
      TOOL_CLASSES.map { |klass| definition_for(klass) }
    end

    def self.definition_for(klass)
      name = klass.tool_name
      {
        name: name,
        description: klass.description_value,
        input_schema: klass.input_schema_value.to_h,
        capability_descriptor: PermissionProvider.capability_descriptor(DESCRIPTORS.fetch(name))
      }
    end

    def handle(tool_name, params, server_context)
      klass = TOOL_CLASSES.find { |candidate| candidate.tool_name == tool_name.to_s }
      return MCP::Tool::Response.new([ { type: "text", text: "Unknown monitors tool: #{tool_name.inspect}" } ], error: true) unless klass

      klass.call(**self.class.symbolize(params), server_context: server_context)
    rescue StandardError => e
      Rails.logger.error("[Monitors::ChatToolSet] #{e.class}: #{e.message}")
      MCP::Tool::Response.new([ { type: "text", text: "Error: #{e.class}: #{e.message}" } ], error: true)
    end

    def self.symbolize(params)
      (params || {}).each_with_object({}) { |(key, value), normalized| normalized[key.to_sym] = value }
    end
  end
end
