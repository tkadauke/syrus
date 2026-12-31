module VideoWalkthroughs
  # Behavior for the `slug_type` manifest declaration in video_walkthroughs.rb,
  # which owns the prefix and label.
  class SlugType
    def self.record_for(id, user:) = records_for([ id ], user:)[id]

    def self.records_for(ids, user:)
      return {} unless user

      chats = user.accessible_chat_sessions.active.where(chat_participants: { hidden_at: nil })
      VideoWalkthroughs::Walkthrough.where(id: ids, chat_session_id: chats.select(:id)).index_by(&:id)
    end

    def self.web_path(record)
      "/chats/#{record.chat_session_id}#walkthrough-#{record.id}"
    end
  end
end
