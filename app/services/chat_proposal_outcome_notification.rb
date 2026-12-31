class ChatProposalOutcomeNotification
  SOURCE = "proposal_notification".freeze

  def self.deliver_batch!(chat, batch_id, rows, &on_idle)
    counts = {
      "jobs" => rows.count { |row| row["job_id"] },
      "epics" => rows.count { |row| row["epic_id"] },
      "children" => rows.sum { |row| Array(row["children"]).size }
    }
    summary = I18n.t("api.chats.proposal_batch_summary", **counts.symbolize_keys)
    deliver!(chat, {
      "source" => SOURCE, "outcome" => "confirmed", "proposal_batch_id" => batch_id,
      "text" => summary, "acknowledgment" => summary, "counts" => counts, "confirmations" => rows
    }, &on_idle)
  end

  def self.deliver!(chat_session, content, message: nil)
    ApplicationRecord.transaction do
      chat = ChatSession.lock.find(chat_session.id)
      if chat.turn_in_flight? || chat.agent_busy?
        chat.chat_queued_messages.create!(content: content.merge(ChatQueuedMessage::INTERNAL_ROLE_KEY => "system"))
        chat.update!(last_message_at: Time.current)
      else
        message ||= chat.messages.create!(role: "system", content: content, skip_turn_trigger: true)
        chat.update!(last_message_at: Time.current, turn_in_flight: true)
        if block_given?
          yield message
        else
          ActiveRecord.after_all_transactions_commit { ChatSessions::Creator.enqueue_turn(chat, message) }
        end
      end
    end
  end

  def self.confirmed_message(proposal)
    new(proposal).confirmed_message
  end

  def self.rejected_message(proposal)
    new(proposal).rejected_message
  end

  def self.acknowledgment(proposal, outcome:)
    new(proposal).acknowledgment(outcome: outcome)
  end

  def initialize(proposal)
    @proposal = proposal
  end

  def confirmed_message
    if proposal.job
      return "Proposal \"#{proposal.title}\" was confirmed as #{proposal.job.slug} " \
        "(proposal slug: #{proposal.slug})."
    end

    if proposal.epic
      child_job_labels = proposal.child_proposals.confirmed.includes(:job).filter_map do |child|
        "#{child.job.slug}" if child.job
      end

      if child_job_labels.any?
        return "Proposal \"#{proposal.title}\" was confirmed as #{proposal.epic.slug} " \
          "with child jobs #{child_job_labels.join(", ")} (proposal slug: #{proposal.slug})."
      end
    end

    %(Proposal "#{proposal.title}" was confirmed (proposal slug: #{proposal.slug}).)
  end

  def rejected_message
    %(Proposal "#{proposal.title}" was rejected (proposal slug: #{proposal.slug}).)
  end

  def acknowledgment(outcome:)
    case outcome.to_sym
    when :confirmed
      confirmed_acknowledgment
    when :rejected
      "Rejected proposal #{proposal.slug}."
    else
      raise ArgumentError, "unknown proposal outcome: #{outcome}"
    end
  end

  private

  attr_reader :proposal

  def confirmed_acknowledgment
    return "Confirmed #{proposal.job.slug}." if proposal.job
    return "Confirmed #{proposal.epic.slug}." if proposal.epic

    "Confirmed proposal #{proposal.slug}."
  end
end
