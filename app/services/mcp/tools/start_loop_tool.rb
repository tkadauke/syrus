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
        command = interval ? "/loop #{interval}s #{prompt}" : "/loop #{prompt}"
        result = if interval
          start_periodic(chat, prompt, interval)
        else
          ChatLoopCommand.new(chat_session: chat, user: chat.user).call(command).chat_loop
        end
        Mcp::Tools.success(loop: result.state_payload)
      rescue ArgumentError, ActiveRecord::RecordInvalid => e
        Mcp::Tools.invalid(e.message)
      end

      private

      def start_periodic(chat, prompt, interval)
        raise ArgumentError, "interval_seconds must be at least 60" if interval < ChatLoop::MIN_INTERVAL_SECONDS
        loop_record = nil
        chat.with_lock do
          chat.active_loop&.stop!(reason: "replaced")
          loop_record = chat.chat_loops.create!(user: chat.user, prompt: prompt, cadence: "periodic", interval_seconds: interval,
            status: "active", expires_at: ChatLoop::DEFAULT_LIFETIME.from_now)
        end
        ChatLoopScheduler.schedule!(loop_record)
        loop_record.reload
      end
    end
  end
end
