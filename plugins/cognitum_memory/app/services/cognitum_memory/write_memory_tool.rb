require "mcp"

module CognitumMemory
  class WriteMemoryTool < MCP::Tool
    LEGACY_TOOL_NAME = "cognition_write_memory".freeze

    tool_name "cognitum_write_memory"
    description "Write content the user explicitly asked Cognitum to remember. This is confirmation-gated; only a `saved` outcome confirms persistence."
    input_schema(
      properties: {
        content: { type: "string", minLength: 1, maxLength: 10_000, description: "The exact memory content approved by the user." },
        project_key: { type: "string", maxLength: 200, description: "Optional Cognitum project key." }
      },
      required: %w[content]
    )

    class << self
      def accepts_name?(name) = name.to_s.in?([ tool_name, LEGACY_TOOL_NAME ])

      def call(content:, server_context:, project_key: nil)
        context = Syrus::Host::ToolContext.from_server_context(server_context)
        text = content.to_s.strip
        return response("Memory content is required", error: true) if text.blank?
        return response("Memory content must be 10,000 characters or fewer", error: true) if text.length > 10_000
        return response("Cognitum is not the selected memory provider", error: true) unless ChatToolSet.selected_for?(context.user)

        account = ChatToolSet.write_account_for(context.user)
        unless account
          return response("Cognitum write access is unavailable. Reconnect with a write-capable key and disable read-only mode; retrieval remains available.", error: true)
        end

        result = ConnectedAccounts::AccountClient.with_access(account:, acting_mode: :as_owner,
          scopes: [ "cognition.write" ], purpose: "Write user-approved Cognitum memory", context:,
          target: { url: Client::ENDPOINT.to_s }) do |access|
          access.with_token { |token| Client.new(token:).remember(text:, project_key:) }
        end
        message = case result.fetch("status")
        when "saved" then "Saved to Cognitum."
        when "pending_confirmation" then "Cognitum requires additional confirmation; the memory has not been saved."
        when "drafted" then "Cognitum created a draft; the memory has not been approved or saved."
        when "rejected" then "Cognitum rejected the memory; it was not saved."
        else "Cognitum did not verify that the memory was saved."
        end
        response(message, status: result.fetch("status"))
      rescue ConnectedAccounts::AccountClient::Denied
        response("Cognitum write access is unavailable. Reconnect with a write-capable key and disable read-only mode; retrieval remains available.", error: true)
      rescue Client::AuthenticationError
        response("Cognitum authorization is invalid or revoked. Reconnect the account before writing; retrieval may also be unavailable.", error: true)
      rescue Client::RateLimited
        response("Cognitum is rate limited; the memory was not saved.", error: true)
      rescue Client::ToolError => error
        response("#{error.message}; the memory was not saved.", error: true)
      rescue Client::Error
        response("Cognitum could not verify a save; the memory was not saved.", error: true)
      end

      private

      def response(message, status: nil, error: false)
        payload = { type: "text", text: message }
        payload[:status] = status if status
        MCP::Tool::Response.new([ payload ], error:)
      end
    end
  end
end
