require "mcp"

module Mcp::Tools
  class RuntimeListSessionsTool < MCP::Tool
    extend RuntimeSessionToolSupport

    tool_name "runtime_list_sessions"

    description <<~DESC
      List Runtime Sessions (DOC-17) attached to this Coding Mode chat --
      live dev servers/apps/processes the agent can build, launch, snapshot,
      inspect, and (with a control lease) interact with. Includes stopped and
      failed sessions so history stays visible; check `state` to find the
      active one.
    DESC

    input_schema(properties: {})

    class << self
      def call(server_context:)
        chat_session, guard = runtime_chat_session_from(server_context)
        return guard if guard

        records = chat_session.runtime_sessions.order(:created_at).to_a
        RuntimeSessions::LivenessReconciler.reconcile_all!(records)
        sessions = records.map { |session| RuntimeSessionPresenter.session_payload(session, reconcile_liveness: false) }
        Mcp::Tools.success(sessions: sessions)
      end
    end
  end
end
