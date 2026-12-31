module SlugRefs
  module Types
    class Chat
      include Syrus::Plugin::SlugType

      def self.prefix = "CHAT"
      def self.display_label = "Chat"
      def self.preview_available? = true
      def self.linkable? = false

      def self.navigation_category = "chats"
      def self.navigation_title(record) = record.title

      def self.record_for(id, user:)
        records_for([ id ], user:)[id]
      end

      def self.records_for(ids, user:)
        return {} unless user

        scope = user.accessible_chat_sessions.where(chat_participants: { hidden_at: nil }).active
        scope.where(id: ids).index_by(&:id)
      end

      def self.web_path(record)
        "/chats/#{record.id}"
      end

      def self.api_preview_path(record)
        "/api/v1/app/chats/#{record.id}/preview"
      end
    end
  end
end
