require "mcp"

module Mcp::Tools
  class StartLoopTool < MCP::Tool
    tool_name "start_loop"
    description "Start or replace this chat's loop. Omit interval for immediate continuation; periodic intervals must be at least 60 seconds."
    input_schema(properties: { prompt: { type: "string" }, interval_seconds: { type: "integer", minimum: 60 } }, required: %w[prompt])

    class << self
      def call(prompt:, server_context:, interval_seconds: nil)
        chat = server_context.fetch(:chat_session)
        interval = interval_seconds.present? ? Integer(interval_seconds) : nil
        result = ChatLoopCommand.new(chat_session: chat, user: chat.user).start(prompt: prompt, interval_seconds: interval)
        Mcp::Tools.success(loop: result.state_payload)
      rescue ArgumentError, ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.message)
      end
    end
  end
end
