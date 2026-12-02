require "mcp"

module AgentMemory
  # Workflow-surface tools: an agent running a Step can read, write, search,
  # list, and delete the memories it is allowed to see.
  class McpToolSet
    TOOL_CLASSES = [
      Tools::ReadMemoryTool,
      Tools::WriteMemoryTool,
      Tools::DeleteMemoryTool,
      Tools::SearchMemoriesTool,
      Tools::ListMemoriesTool
    ].freeze

    MUTATION_TOOL_CLASSES = [
      Tools::WriteMemoryTool,
      Tools::DeleteMemoryTool
    ].freeze

    REVIEWER_ROLES = [
      Syrus::Host::AgentRole::WORKFLOW_ADVERSARIAL_REVIEWER,
      Syrus::Host::AgentRole::WORKFLOW_VISUAL_REVIEWER
    ].freeze

    # Chat gets the workflow set plus sharing controls and, for admins, the
    # audit history.
    CHAT_TOOL_CLASSES = {
      essential: [ Tools::WriteMemoryTool, Tools::ReadMemoryTool ].freeze,
      deferred: [
        Tools::SearchMemoriesTool,
        Tools::ListMemoriesTool,
        Tools::DeleteMemoryTool,
        Tools::PublishMemoryTool,
        Tools::UnpublishMemoryTool
      ].freeze
    }.freeze

    def self.available_for?(_repository) = AgentMemory.enabled?

    def self.available_for_context?(context)
      AgentMemory.enabled? && selected_for?(context.user) && handler_classes(context: context).any?
    end

    def self.selected_for?(user)
      return true unless user&.respond_to?(:memory_store_provider)

      user.memory_store_provider.blank? || user.memory_store_provider == "agent_memory"
    end

    def self.tool_definitions(context: nil)
      handler_classes(context: context).map { |klass| definition_for(klass) }
    end

    def self.definition_for(klass)
      {
        name: klass.tool_name,
        description: klass.description_value,
        input_schema: klass.input_schema_value.to_h,
        capability_descriptor: PermissionProvider.capability_descriptor(PermissionProvider::OPERATIONS.fetch(klass.tool_name))
      }
    end

    def self.handler_classes(context: nil)
      return TOOL_CLASSES if context.nil?
      return TOOL_CLASSES - MUTATION_TOOL_CLASSES if REVIEWER_ROLES.include?(context.role)

      TOOL_CLASSES
    end

    def handle(tool_name, params, server_context)
      context = Syrus::Host::ToolContext.from_server_context(server_context)
      unless self.class.selected_for?(context.user)
        return MCP::Tool::Response.new([ { type: "text", text: "Agent Memory tools are unavailable while another memory provider is selected" } ], error: true)
      end
      klass = self.class.handler_classes(context: context).find { |candidate| candidate.tool_name == tool_name.to_s }
      unless klass
        return MCP::Tool::Response.new([ { type: "text", text: "Unknown Agent Memory tool: #{tool_name.inspect}" } ], error: true)
      end

      klass.call(**self.class.symbolize(params), server_context: server_context)
    rescue StandardError => e
      Rails.logger.error("[AgentMemory::McpToolSet] #{e.class}: #{e.message}")
      MCP::Tool::Response.new([ { type: "text", text: "Error: #{e.class}: #{e.message}" } ], error: true)
    end

    def self.symbolize(params)
      (params || {}).each_with_object({}) { |(key, value), normalized| normalized[key.to_sym] = value }
    end
  end
end
