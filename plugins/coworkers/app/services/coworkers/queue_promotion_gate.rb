module Coworkers
  class QueuePromotionGate
    def self.allow_chat_queue_promotion?(chat_session:)
      link = Coworkers::Chat.includes(:coworker).find_by(chat_session_id: chat_session.id)
      return true unless link
      return false unless link.coworker

      link.coworker.lock!
      link.coworker.state == "active"
    end
  end
end
