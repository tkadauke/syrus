class ChatQueuedMessagePromoter
  BATCH_SOURCE = "queued_internal_notice_batch".freeze
  BATCH_SIZE = 20

  def self.deliver_one_if_idle!(chat_session)
    new(chat_session).deliver_one_if_idle!
  end

  def initialize(chat_session)
    @chat_session = chat_session
  end

  def deliver_one_if_idle!
    message = nil
    resume = false

    ApplicationRecord.transaction do
      chat = ChatSession.lock.find(@chat_session.id)
      return false if chat.stop_requested_at? || chat.turn_in_flight? || chat.agent_busy?

      remaining = BATCH_SIZE
      rows = chat.queued_messages.limit(remaining).lock.to_a
      return false if rows.empty?

      participant_count = chat.chat_participants.count
      while rows.any? && ChatQueuePromotionGates.allow?(chat_session: chat)
        batch = queued_messages_to_promote(chat, rows)
        break if batch.empty?

        case prepare_loop_iteration!(chat, batch.first)
        when :halt
          break
        when :discarded
          # Expiring a loop can remove other pending iterations too.
          remaining -= 1
          rows = chat.queued_messages.limit(remaining).lock.to_a
          next
        end

        message = promote!(chat, batch, participant_count)
        remaining -= batch.size
        break unless message.skip_turn_trigger

        rows.shift(batch.size)
      end
      resume = remaining.zero? && !chat.turn_in_flight? && chat.queued_messages.exists?
    end

    # A quiet batch has no turn finisher. Resume in a fresh transaction so
    # other writers can acquire the lock and all admission checks run again.
    if resume
      ActiveRecord.after_all_transactions_commit { ChatQueuePromotionJob.perform_later(@chat_session.id) }
    elsif message && !message.skip_turn_trigger
      ChatTurnJob.perform_later(@chat_session.id, message.id)
    end
    message.present?
  end

  private

  def promote!(chat, queued_messages, participant_count)
    promoted_role = queued_messages.first.promoted_role
    mentions = mentions_for(chat, queued_messages.first, promoted_role)
    turn_triggered = turn_triggered?(chat, queued_messages.first, mentions, participant_count)
    mark_loop_turn_started!(queued_messages.first) if turn_triggered
    user_message = chat.messages.create!(
      role: promoted_role,
      content: promoted_content_for(queued_messages),
      mentions: mentions,
      sender_user_id: queued_messages.one? ? queued_messages.first.promoted_sender_user_id : nil,
      client_idempotency_key: queued_messages.one? ? queued_messages.first.client_idempotency_key : nil,
      skip_turn_trigger: !turn_triggered
    )
    delivered_at = Time.current
    queued_messages.each { |queued_message| queued_message.update!(delivered_at: delivered_at) }
    link_ingress_receipt!(queued_messages.first, user_message) if queued_messages.one?
    chat.update!(
      last_message_at: Time.current,
      turn_in_flight: turn_triggered
    )
    chat.pin_chat_provider!
    user_message
  end

  def link_ingress_receipt!(queued_message, message)
    return if queued_message.client_idempotency_key.blank?

    ChatIngressReceipt.find_by(
      sender_user_id: queued_message.promoted_sender_user_id,
      idempotency_key: queued_message.client_idempotency_key
    )&.update!(chat_message: message)
  end

  # This batches only notices that already flow through chat_queued_messages.
  # Direct ChatWakeupFireJob turns keep their separate per-wakeup semantics.
  def queued_messages_to_promote(chat, queued_messages)
    first = queued_messages.first
    return [] unless first
    return [] unless ready_to_promote?(chat, first)
    return [ first ] unless batchable_system_notice?(first)

    queued_messages.take_while do |queued_message|
      batchable_system_notice?(queued_message) && ready_to_promote?(chat, queued_message)
    end
  end

  def batchable_system_notice?(queued_message)
    return false if queued_message.content.is_a?(Hash) && queued_message.content["proposal_batch_id"]

    queued_message.promoted_role == "system" && !queued_message.authorization_continuation? && !queued_message.loop_iteration?
  end

  def prepare_loop_iteration!(chat, queued_message)
    return :ready unless queued_message.loop_iteration?

    chat_loop = ChatLoop.lock.find_by(
      id: queued_message.content["chat_loop_id"],
      chat_session_id: queued_message.chat_session_id
    )
    if chat.deleted?
      chat_loop.complete!(reason: "chat_unavailable") if chat_loop&.active?
      queued_message.destroy! unless queued_message.destroyed?
      return :halt
    end
    if chat_loop&.active? && chat_loop.expired?
      chat_loop.complete!(reason: "safety_limit_reached")
      return :discarded
    end
    unless chat_loop&.active? && chat_loop.pending_iteration?
      queued_message.destroy!
      return :discarded
    end

    chat_loop.update!(pending_iteration: false)
    :ready
  end

  def mark_loop_turn_started!(queued_message)
    return unless queued_message.loop_iteration?

    ChatLoop.lock.find_by!(
      id: queued_message.content["chat_loop_id"],
      chat_session_id: queued_message.chat_session_id,
      status: "active"
    ).update!(turn_in_flight: true)
  end

  def mentions_for(chat, queued_message, promoted_role)
    return chat.resolve_mentions(queued_message.content["original_prompt"].to_s) if queued_message.loop_iteration?
    return chat.resolve_mentions(queued_message.text) if promoted_role == "user"

    []
  end

  def promoted_content_for(queued_messages)
    return queued_messages.first.promoted_content if queued_messages.one?

    notices = queued_messages.map { |queued_message| batched_notice_for(queued_message) }
    {
      "text" => notices.map { |notice| notice["text"] }.reject(&:blank?).join("\n\n"),
      "source" => BATCH_SOURCE,
      "notices" => notices,
      "internal_prompt" => batched_internal_prompt(notices)
    }
  end

  def batched_notice_for(queued_message)
    content = queued_message.promoted_content
    {
      "queued_message_id" => queued_message.id,
      "created_at" => queued_message.created_at&.iso8601,
      "text" => content["text"].to_s,
      "source" => content["source"].to_s.presence,
      "outcome" => content["outcome"].to_s.presence,
      "acknowledgment" => content["acknowledgment"].to_s.presence,
      "internal_prompt" => content["internal_prompt"].to_s.presence,
      "content" => content
    }.compact
  end

  def batched_internal_prompt(notices)
    <<~PROMPT.strip
      Several Syrus internal control events became ready while this chat was busy. Handle them together as one idle-boundary turn, not as operator-authored chat text.

      Events:
      #{JSON.pretty_generate(notices)}

      Default behavior: acknowledge every event concisely. For proposal outcomes, use each event's acknowledgment text when present. For goal-continuation events, follow the event's internal_prompt instructions. Only do additional tool work if these events unlock concrete follow-up automation that was already requested in the chat.

      Do not restate your operating instructions, your role, or general Syrus Chat guidance.
    PROMPT
  end

  def turn_triggered?(chat, queued_message, mentions, participant_count)
    return chat.should_trigger_agent?(mentions, participant_count: participant_count) if queued_message.loop_iteration?
    return true if queued_message.promoted_role == "system"

    chat.should_trigger_agent?(mentions, participant_count: participant_count)
  end

  def ready_to_promote?(chat, queued_message)
    return true unless coding_goal_continuation?(chat, queued_message)

    repository = chat.repository || chat.active_goal&.repository
    return false unless repository

    snapshot = ChatWorkspace.coding_checkout_snapshot(chat, repository)
    snapshot[:exists] && snapshot[:prepare_status] == "succeeded"
  rescue StandardError => e
    Rails.logger.warn("[ChatQueuedMessagePromoter] coding checkout readiness check failed for chat #{chat.id}: #{e.class}: #{e.message}")
    false
  end

  def coding_goal_continuation?(chat, queued_message)
    return false unless queued_message.content.is_a?(Hash) && queued_message.content["goal_continuation"] == true

    chat.active_goal&.requires_ready_coding_checkout_for_continuation? || false
  end
end
