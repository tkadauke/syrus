# The preview has no indexing worker. Index only the records this browser test reads.
user = User.find_by!(email_address: "demo@syrus.local")
chat = ChatSession.find_or_create_by!(user:, title: "Navigation anchor fixture")
[ [ "user", "azurite azurite azurite" ], [ "assistant", "A longer discussion about azurite and release planning" ] ].each do |role, text|
  message = chat.messages.detect { |row| row.content == { "text" => text } }
  message ||= ChatMessage.create!(chat_session: chat, role:, content: { "text" => text })
  ChatMessageSearchIndex.insert(message)
end
GlobalSearch::EpicIndex.upsert(Epic.find_by!(title: "Preview the operator workflow"))
