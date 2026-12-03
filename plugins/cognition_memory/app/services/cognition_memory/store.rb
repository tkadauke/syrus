module CognitionMemory
  class Store
    include Syrus::Host::MemoryStore

    INTENT = "Retrieve human-approved preferences, decisions, and reusable skills relevant to the user's current Syrus work.".freeze
    MAX_CONTEXT_BYTES = 8.kilobytes
    MAX_CONTEXT_ITEMS = 100

    def self.key = :cognition
    def self.display_name = "Cognition"

    def self.prompt_context(context)
      return if context.user.blank?

      context_text(context.user, byte_budget: MAX_CONTEXT_BYTES).to_s
    end

    def self.chat_context_lines(context)
      return if context.user.blank?

      content_budget = [ context.byte_budget.to_i - 4, 0 ].max
      text = context_text(context.user, byte_budget: content_budget).squish
      return [] if text.blank?

      [ "  - #{text}" ]
    end

    def self.chat_instructions(context)
      return if context.request_id == :decline

      <<~TEXT.strip
        ## Memory

        Cognition supplies matched, human-approved skills and judgment as advisory context. Apply it only when it fits the current work and keep normal instruction priority. A no-match is intentional; do not invent or substitute memory.

        When the user explicitly asks to remember or memorize content, use `cognition_write_memory` with that approved content. The call is confirmation-gated by Syrus. Report persistence only when the tool returns `saved`; describe `pending_confirmation`, `drafted`, `rejected`, and `unknown` outcomes exactly, because Cognition remains the approval authority. Never claim that a draft or confirmation request is saved memory.

        If `cognition_write_memory` is not in your available tools, explain that the user must reconnect Cognition with a write-capable key and disable read-only mode. Retrieval continues working with a read-only connection.
      TEXT
    end

    def self.context_text(user, byte_budget:)
      return "" if user.blank? || byte_budget <= 0

      account = ConnectedAccounts::Account.find_by(owner_kind: "user", owner_user_id: user.id,
        provider: "cognition", status: "connected")
      return "" unless account

      result = with_access(account, user) do |access|
        access.with_token { |token| Client.new(token:).assist(intent: INTENT) }
      end
      render(result, byte_budget: [ byte_budget, MAX_CONTEXT_BYTES ].min)
    rescue ConnectedAccounts::AccountClient::Denied, Client::Error
      ""
    end
    private_class_method :context_text

    def self.with_access(account, user, &block)
      context = Syrus::Host::ToolContext.new(surface: :api, role: nil, user:,
        permission_authorization: { tool_name: "cognition_memory.context", invocation_fingerprint: "memory_store" })
      ConnectedAccounts::AccountClient.with_access(account:, acting_mode: :as_owner,
        scopes: [ "cognition.read" ], purpose: "Retrieve approved Cognition context", context:,
        target: { url: Client::ENDPOINT.to_s }, &block)
    end
    private_class_method :with_access

    def self.render(result, byte_budget:)
      return "" if result["requires_confirmation"]

      rendered = String.new
      values = %w[skills decisions memories skill_invocations].lazy.flat_map { |key| Array(result[key]) }
      values.first(MAX_CONTEXT_ITEMS).each do |value|
        next unless value.is_a?(Hash)

        text = value["content"].presence || value["body"].presence || value["summary"].presence || value["instructions"].presence
        next unless text

        separator = rendered.empty? ? "" : "\n"
        remaining = byte_budget - rendered.bytesize - separator.bytesize
        break unless remaining.positive?

        rendered << separator << text.to_s.safe_byteslice(0, remaining)
      end
      rendered
    end
    private_class_method :render
  end
end
