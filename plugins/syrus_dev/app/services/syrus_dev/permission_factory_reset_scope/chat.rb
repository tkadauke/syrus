module SyrusDev
  class PermissionFactoryResetScope::Chat < PermissionFactoryResetScope
    def self.targets(query)
      rows = Syrus::Host::ChatSessionRecord.where.not(user_id: nil).joins(:user).preload(:user).order(id: :desc)
      matching(rows, %w[chat_sessions.title users.email_address users.first_name users.last_name users.name], query.split).map do |chat|
        { id: chat.id.to_s, label: [ chat.title.presence, chat.user.email_address, "CHAT-#{chat.id}" ].compact.join(" · ") }
      end
    end

    def chat = @chat ||= Syrus::Host::ChatSessionRecord.find(id)
    def users = Syrus::Host::UserRecord.where(id: chat.user_id)
    def leases = Syrus::Host::PermissionLease.where(chat_session_id: chat.id)
    def requests = Syrus::Host::ChatPendingActionRecord.where(request_kind: "authorization_request", chat_session_id: chat.id)
  end
end
