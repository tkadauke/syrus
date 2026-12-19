require "mcp"

module Mcp::Tools
  class DismissChatEventTool < MCP::Tool
    tool_name "dismiss_chat_event"

    description <<~DESC
      Silently completes the current deterministic event-triggered chat turn.
      Use only after inspecting current referenced state and deciding that no
      operator-facing response or action is useful.
    DESC

    input_schema(
      properties: {
        reason: { type: "string", description: "A concise reason the event needs no operator-facing response." }
      },
      required: %w[reason]
    )

    class << self
      def call(reason:, server_context:)
        event_id = Integer(server_context[:scoped_event_id], exception: false)
        return Mcp::Tools.invalid("this is not an event-triggered turn") unless event_id

        reason = Mcp::Tools.utf8(reason).strip.safe_byteslice(0, 500)
        return Mcp::Tools.invalid("reason is required") if reason.blank?

        event = ChatScopedEvent.find_by(id: event_id, chat_session_id: server_context[:chat_session]&.id)
        return Mcp::Tools.invalid("triggering scoped event was not found") unless event&.deterministic?

        event.with_lock do
          return Mcp::Tools.success(dismissed: true, already_dismissed: true) if event.dismissed?
          return Mcp::Tools.invalid("scoped event delivery is already complete") if event.terminal_delivery?

          event.mark_dismissed!(reason: reason)
        end
        Mcp::Tools.success(dismissed: true)
      end
    end
  end
end
