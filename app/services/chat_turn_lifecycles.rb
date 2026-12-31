require "delegate"

class ChatTurnLifecycles
  class Default
    def self.applies_to?(**) = true

    def initialize(chat_session:, user_message:)
      @chat_session = chat_session
      @user_message = user_message
    end

    def admission = {}
    def context = @chat_session
    def isolated_workspace? = false
    def synchronize(&block) = block.call
  end

  # Solid Queue serializes chat turns but may accept the same notice twice
  # when the enqueue response is lost. Check the durable reply inside the
  # lifecycle lock, after any queue routing and before starting another turn.
  class BatchConfirmation < SimpleDelegator
    def initialize(lifecycle, notice)
      super(lifecycle)
      @notice = notice
    end

    def synchronize(&block)
      __getobj__.synchronize do
        next if ChatMessage.exists?(chat_session_id: @notice.chat_session_id, chat_turn_message_id: @notice.id, role: "assistant")

        Current.set(proposal_batch_notice: @notice, &block)
      end
    end
  end

  def self.for(chat_session:, user_message:)
    lifecycle = resolve(chat_session:, user_message:)
    content = user_message.content
    return lifecycle unless user_message.role == "system" && content.is_a?(Hash) &&
      content["source"] == ChatProposalOutcomeNotification::SOURCE && content["proposal_batch_id"]

    BatchConfirmation.new(lifecycle, user_message)
  end

  def self.resolve(chat_session:, user_message:)
    provider = Syrus::Plugin::ChatIntegration.contributions(:turn_lifecycles).find do |candidate|
      Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
        extension_point: :chat_turn_lifecycle, provider: candidate, operation: :applies_to,
        on_decline: false
      ) { candidate.applies_to?(chat_session:, user_message:) })
    end
    return Default.new(chat_session:, user_message:) unless provider

    lifecycle = Syrus::PluginInvocation.call(
      extension_point: :chat_turn_lifecycle, provider:, operation: :initialize, on_decline: nil
    ) { provider.new(chat_session:, user_message:) }
    Syrus::PluginInvocation.value(lifecycle) || Default.new(chat_session:, user_message:)
  end
  private_class_method :resolve
end
