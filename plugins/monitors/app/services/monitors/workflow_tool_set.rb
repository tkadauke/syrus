require "mcp"

module Monitors
  # The monitor tools an investigation agent can reach: the two that read the
  # records behind its input, and the one it reports through. Offered only to
  # the agent of a Job that is a monitor investigation.
  class WorkflowToolSet
    include Syrus::Host::McpToolSet

    TOOL_CLASSES = [
      McpTools::MonitorShowTool,
      McpTools::MonitorRunsTool,
      McpTools::SubmitMonitorInvestigationTool
    ].freeze

    DESCRIPTORS = {
      "monitor_show" => "monitors/show@v1",
      "monitor_runs" => "monitors/runs@v1",
      "submit_monitor_investigation" => "monitors/submit_investigation@v1"
    }.freeze

    def self.available_for?(repository)
      Monitors.enabled? && repository.present?
    end

    def self.available_for_context?(context)
      return false unless context.run? && Syrus::Host::AgentRole::WORKFLOW_ROLES.include?(context.role)

      available_for?(context.repository) && context.job.present? && Investigation.for_job(context.job.id).present?
    end

    def self.tool_definitions(context: nil)
      return [] if context && !available_for_context?(context)

      TOOL_CLASSES.map do |klass|
        {
          name: klass.tool_name,
          description: klass.description_value,
          input_schema: klass.input_schema_value.to_h,
          capability_descriptor: PermissionProvider.capability_descriptor(DESCRIPTORS.fetch(klass.tool_name))
        }
      end
    end

    def handle(tool_name, params, server_context)
      klass = TOOL_CLASSES.find { |candidate| candidate.tool_name == tool_name.to_s }
      return Syrus::Host::McpTools.invalid("Unknown monitors workflow tool: #{tool_name.inspect}") unless klass

      klass.call(**ChatToolSet.symbolize(params), server_context: server_context)
    rescue StandardError => e
      Rails.logger.error("[Monitors::WorkflowToolSet] #{e.class}: #{e.message}")
      Syrus::Host::McpTools.invalid("#{e.class}: #{e.message}")
    end
  end
end
