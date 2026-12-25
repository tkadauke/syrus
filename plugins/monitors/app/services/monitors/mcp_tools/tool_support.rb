require "mcp"

module Monitors
  module McpTools
    # What every monitor tool shares: the administrator check, the chat session,
    # and how a typed refusal is returned. A refusal is data -- its code, path
    # and fields -- with its translation alongside; a caller branches on the
    # code and never reads the message.
    module ToolSupport
      private

      def chat_session_of(server_context) = server_context.fetch(:chat_session)

      # The refusal to return when the caller may not use monitors, else nil. A
      # chat caller must be an administrator; an agent run may read monitors
      # only while it is the investigation of one (a run is never an
      # administrator's own request).
      def administrator_refusal(server_context)
        return investigation_refusal(server_context) unless server_context.key?(:chat_session)
        return nil if chat_session_of(server_context).user.admin?

        refusal_response([ Refusal.new(:administrator_required) ])
      end

      def investigation_refusal(server_context)
        job = Syrus::Host::ToolContext.from_server_context(server_context).job
        return nil if job && Investigation.for_job(job.id)

        refusal_response([ Refusal.new(:not_a_monitor_investigation) ])
      end

      def refusal_response(refusals)
        refusals = Array(refusals)
        issues = refusals.map { |refusal| refusal.to_h.merge(message: refusal.message) }
        body = { error: { code: refusals.first.code.to_s, message: refusals.first.message, issues: issues } }
        MCP::Tool::Response.new([ { type: "text", text: JSON.generate(body) } ], error: true)
      end

      def answer(payload) = Syrus::Host::McpTools.success(payload)

      # Runs `block` for an administrator in a chat; the block's value is the
      # tool response. A raised ActiveRecord::RecordNotFound cannot happen: every
      # lookup is a typed refusal.
      def guarded(server_context)
        refusal = administrator_refusal(server_context)
        return refusal if refusal

        yield server_context[:chat_session]
      end
    end

    # The tools that change something. They check the change first and refuse
    # with a typed reason before any card exists; only a change that passes
    # gets a pending action, which the operator confirms.
    module WriteToolSupport
      include ToolSupport
      private

      def request_change(server_context, tool:, arguments:, summary:)
        guarded(server_context) do |chat_session|
          operation = Operations.for(tool).new(arguments, actor: chat_session.user)
          checked = operation.check
          next refusal_response(checked.refusals) unless checked.ok?

          action = create_pending_action_for_current_message!(
            server_context, chat_session,
            action: tool, requested_by: "agent",
            payload: { "arguments" => operation.params, "summary" => summary, "preview" => checked.value.deep_stringify_keys }
          )
          answer(checked.value.merge(pending_action_id: action.id, state: action.state, message: summary))
        end
      end
    end
  end
end
