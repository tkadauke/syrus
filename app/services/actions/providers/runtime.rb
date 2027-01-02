module Actions
  module Providers
    module Runtime
      KEY = "runtime"

      module_function

      def discover(context)
        target = context.focus
        return {} unless target && target[:type] == "runtime" && Feature.coding_mode_enabled?

        chat_id = target[:revision].split(":").first
        chat = context.user.accessible_chat_sessions.active.find_by(id: chat_id)
        return {} unless chat&.runtime_sessions_supported?

        session = chat.runtime_sessions.find_by(id: target[:id])
        return {} unless session && session.id.to_s == target[:id]

        available(session, context.user, target[:revision])
      end

      def available(session, user, revision)
        return {} unless session.active? && RuntimeSessionProviders.all.any? { |provider| provider.provider_key == session.provider_key }

        mine = session.active_user_input_lease("operator:#{user.id}")
        agent = session.active_agent_input_lease
        return {} unless revision == [ session.chat_session_id, session.provider_key, session.state, agent&.id, mine&.id ].join(":")

        rows = { "capture" => true, "logs" => true }
        rows["release_control"] = true if mine
        rows["take_control"] = true unless mine || session.state == "stopping" || session.active_input_leases.any? { |lease| lease.owner == "user" }
        rows
      end

      def lookup(*) = []
    end
  end
end
