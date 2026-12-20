class ChatQueuePromotionGates
  def self.allow?(chat_session:)
    Syrus::Plugin::ChatIntegration.contributions(:queue_promotion_gates).all? do |provider|
      result = Syrus::PluginInvocation.call(
        extension_point: :chat_queue_promotion_gate,
        provider: provider,
        operation: :allow_chat_queue_promotion?,
        on_decline: false
      ) do
        provider.allow_chat_queue_promotion?(chat_session:)
      end
      Syrus::PluginInvocation.value(result) == true
    end
  end
end
