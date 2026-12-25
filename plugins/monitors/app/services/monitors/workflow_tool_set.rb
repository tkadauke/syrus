require "mcp"

module Monitors
  # The tools an investigation Job's agent can reach: read the whole failing
  # run, and report the typed verdict with its one proposed fix. They exist
  # only for the implementing agent of a Job that is the investigation of an
  # incident, and each acts on that investigation alone.
  class WorkflowToolSet
    include Syrus::Plugin::McpToolSet

    TOOL_CLASSES = [
      McpTools::ReadMonitorInvestigationInputTool,
      McpTools::SubmitMonitorInvestigationTool
    ].freeze

    def self.available_for?(_repository) = Monitors.enabled?

    def self.available_for_context?(context)
      Monitors.enabled? && context.run? && context.role == Syrus::Host::AgentRole::WORKFLOW_IMPLEMENT &&
        !context.job.nil? && Investigation.exists?(job_id: context.job.id)
    end

    def self.tool_definitions(context: nil)
      return [] if context && !available_for_context?(context)

      TOOL_CLASSES.map do |klass|
        {
          name: klass.tool_name,
          description: klass.description_value,
          input_schema: klass.input_schema_value.to_h,
          capability_descriptor: PermissionProvider.capability_descriptor(PermissionProvider::INVESTIGATION_OPERATIONS.fetch(klass.tool_name))
        }
      end
    end

    def handle(tool_name, params, server_context)
      context = Syrus::Host::ToolContext.from_server_context(server_context)
      return Syrus::Host::McpTools.unauthorized("Monitor investigation tools are only available to an investigation's agent") unless self.class.available_for_context?(context)

      klass = TOOL_CLASSES.find { |candidate| candidate.tool_name == tool_name.to_s }
      return Syrus::Host::McpTools.invalid("Unknown monitors tool: #{tool_name.inspect}") unless klass

      klass.call(**self.class.symbolize(params), server_context: server_context)
    rescue StandardError => e
      Rails.logger.error("[Monitors::WorkflowToolSet] #{e.class}: #{e.message}")
      MCP::Tool::Response.new([ { type: "text", text: "Error: #{e.class}: #{e.message}" } ], error: true)
    end

    def self.symbolize(params)
      (params || {}).each_with_object({}) { |(key, value), normalized| normalized[key.to_sym] = value }
    end
  end
end
