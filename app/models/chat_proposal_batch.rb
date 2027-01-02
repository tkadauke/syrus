class ChatProposalBatch < ApplicationRecord
  class DispatchFailed < StandardError; end

  belongs_to :user
  belongs_to :chat_session

  def payload
    { id: id, complete: completed_at.present?, results: results.map { |row| row.except("destination") } }
  end

  def process!
    chat = user.accessible_chat_sessions.active.find_by(id: chat_session_id)
    return unless chat

    if pending_turns.nil?
      file_proposals(chat)
      prepare_notifications!
    end
    dispatch_pending_turns!
  end

  private

  def file_proposals(chat)
    proposals = chat.proposals.where(id: proposal_ids).in_order_of(:id, proposal_ids).to_a
    # Include intermediate prerequisites in the sort even when only the
    # endpoints of a chain were selected. The filer owns implicit cascades.
    closure = ChatProposal.transitive_upstream_closure(proposals) { |card| card.chat_session_id == chat.id }
    ordered_ids = ChatProposal.topological_sort(proposals | closure.to_a).map(&:id) & proposal_ids
    (ordered_ids | proposal_ids).each { |proposal_id| process_item(chat, proposal_id) }
  end

  # A nil map means no notices have been created. Commit each idle message
  # with its dispatch intent before a queue worker can read the message.
  # Busy chats already have a durable queued notice for the promoter.
  def prepare_notifications!
    with_lock do
      return if pending_turns || completed_at

      pending = {}

      groups = results.reject { |row| row["error"] }.group_by { |row| row.fetch("destination") }
      user.accessible_chat_sessions.active.where(id: groups.keys).order(:id).each do |target|
        destination = target.id
        rows = groups.fetch(destination)
        ChatProposalOutcomeNotification.deliver_batch!(target, id, rows.map { |row| row.except("destination") }) do |message|
          pending[destination.to_s] = message.id
        end
      end
      update!(pending_turns: pending, completed_at: pending.empty? ? Time.current : nil)
    end
  end

  def dispatch_pending_turns!
    return if pending_turns.empty?

    targets = user.accessible_chat_sessions.active.where(id: pending_turns.keys).index_by { |chat| chat.id.to_s }
    messages = ChatMessage.where(chat_session_id: targets.keys, id: pending_turns.values).index_by(&:id)
    pending_turns.keys.each do |destination|
      with_lock do
        message_id = pending_turns[destination]
        next unless message_id

        target = targets[destination]
        message = messages[message_id]
        if target && message && message.chat_session_id == target.id
          next unless enqueue_turn(target, message)
        end
        remaining = pending_turns.except(destination)
        update!(pending_turns: remaining, completed_at: remaining.empty? ? Time.current : nil)
      end
    end
    raise DispatchFailed if pending_turns.any?
  end

  def enqueue_turn(target, message)
    ChatSessions::Creator.enqueue_turn(target, message)
  rescue StandardError => error
    Rails.error.report(error, handled: true)
    false
  end

  # Save the outcome in the same transaction as the filing. A repeated
  # submission or restarted worker can safely skip every committed item.
  def process_item(chat, proposal_id)
    confirmation = ChatProposalConfirmation.new(user: user, route_to_backlog: route_to_backlog, start: !route_to_backlog)
    with_lock do
      return if recorded?(proposal_id)

      proposal = chat.proposals.find(proposal_id)
      ChatProposalBatchReview.verify!(proposal, reviewed_versions, results) if reviewed_versions
      confirmation.confirm!(proposal) do |card, result, started|
        filings = confirmations(card, result, started)
        update!(results: results + filings.values)
        ActiveRecord.after_all_transactions_commit do
          filings.each_key { |filed| confirmation.publish!(filed, result, individual: !card.epic_bundle?) }
        end
      end
    end
  rescue ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout
    raise
  rescue StandardError => error
    with_lock do
      if recorded?(proposal_id)
        # A callback failed after the filing committed. Keep the success.
        Rails.error.report(error, handled: true)
        next
      end

      update!(results: results + [ { "proposal_id" => proposal_id, "error" => error_message(error) } ])
    end
  end

  def recorded?(proposal_id)
    results.any? { |row| row["proposal_id"] == proposal_id }
  end

  def confirmations(card, result, started)
    if card.epic_bundle?
      return { card => receipt(card).merge("children" => result.job_proposals.map { |child| mapping(child) }, "started" => started) }
    end

    # The filer returns the entire dependency closure, including old filings.
    # Attribute only work actually created in this transaction to the batch.
    jobs = result.jobs.map(&:id).to_set
    epics = result.epics.map(&:id).to_set
    result.proposals.each_with_object({}) do |filed, filings|
      next unless jobs.include?(filed.job_id) || epics.include?(filed.epic_id)
      raise ArgumentError, I18n.t("services.proposal_dependencies.unavailable", target: filed.slug) if recorded?(filed.id)

      filings[filed] = receipt(filed)
    end
  end

  def receipt(card)
    mapping(card).merge("destination" => card.response_chat_session_id || chat_session_id)
  end

  def mapping(card)
    { "proposal_id" => card.id, "proposal_slug" => card.slug, "job_id" => card.job_id, "epic_id" => card.epic_id }.compact
  end

  def error_message(error)
    case error
    when ActiveRecord::RecordNotFound
      I18n.t("api.chats.errors.proposal_inactive")
    when ActiveRecord::RecordInvalid
      error.record.errors.full_messages.to_sentence
    when ArgumentError, Epic::NotStartable, ChatProposalConfirmation::Forbidden
      error.message
    else
      Rails.error.report(error, handled: true)
      I18n.t("api.chats.errors.filing_failed")
    end
  end
end
