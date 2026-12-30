class ChatQueuePromotionJob < ApplicationJob
  queue_as :chat

  def perform(chat_session_id)
    chat = ChatSession.active.find_by(id: chat_session_id)
    ChatQueuedMessagePromoter.deliver_one_if_idle!(chat) if chat
  end
end
