module Syrus
  module Plugin
    # Prevents queued chat content from being promoted while plugin-owned
    # participant state makes the chat inactive.
    # Implementations provide .allow_chat_queue_promotion?(chat_session:).
    module ChatQueuePromotionGate
      def self.included(base) = base.extend(self)
    end
  end
end
