module CognitumMemory
  class ChatToolSet
    def self.available_for?(chat_session, tier:)
      tier.to_sym == :essential && CognitumMemory.enabled? && selected_for?(chat_session&.user) && write_account_for(chat_session&.user).present?
    end

    def self.tool_definitions(tier:, chat_session: nil)
      return [] if tier && tier.to_sym != :essential
      return [] if chat_session && !available_for?(chat_session, tier: :essential)

      [ {
        name: WriteMemoryTool.tool_name,
        description: WriteMemoryTool.description_value,
        input_schema: WriteMemoryTool.input_schema_value.to_h,
        mutation: true,
        capability_descriptor: PermissionProvider.capability_descriptor(PermissionProvider::OPERATION)
      } ]
    end

    def self.selected_for?(user) = user&.memory_store_provider == "cognitum"

    def self.write_account_for(user)
      return if user.blank?

      ConnectedAccounts::Account.where(owner_kind: "user", owner_user_id: user.id,
        provider: "cognitum", status: "connected").find do |account|
        account.effective_scope_ceiling.include?("cognition.write")
      end
    end

    def handle(tool_name, params, server_context)
      return error("Unknown Cognitum memory tool: #{tool_name.inspect}") unless WriteMemoryTool.accepts_name?(tool_name)

      WriteMemoryTool.call(**(params || {}).symbolize_keys, server_context:)
    rescue StandardError => error
      Rails.logger.error("[CognitumMemory::ChatToolSet] #{error.class}")
      self.error("Cognitum memory is temporarily unavailable")
    end

    private

    def error(message) = MCP::Tool::Response.new([ { type: "text", text: message } ], error: true)
  end
end
