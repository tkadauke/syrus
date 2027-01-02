# Run on the worker with the workspace volume, in the same lane as cleanup
# and turns. Both operations are safe if archive cleanup never ran.
class ChatSessionRestoreJob < ApplicationJob
  queue_as :chat

  limits_concurrency to: 1, group: ChatTurnJob::CONCURRENCY_GROUP,
    key: ->(id) { "chat:#{id}" }, duration: 30.minutes

  def perform(id)
    chat = ChatSession.active.find_by(id:)
    return unless chat

    ChatWorkspace.ensure_root!(chat)
    chat.messages.active.find_each { |message| ChatMessageSearchIndex.insert(message) }
  end
end
