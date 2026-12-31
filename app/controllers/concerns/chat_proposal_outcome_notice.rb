# Proposal-outcome agent notification extracted from ChatsController: posts a
# system message telling the agent a proposal was confirmed/rejected and
# builds its control-content payload. Kept private on include.
module ChatProposalOutcomeNotice
  private

  def notify_agent_of_proposal_outcome(message)
    response_chat_id = message.content.to_h["response_chat_session_id"]
    chat_session = response_chat_id ? ChatSession.find_by(id: response_chat_id) : message.chat_session
    return unless chat_session

    if chat_session != message.chat_session
      message = chat_session.messages.create!(
        role: "system",
        content: message.content.except("response_chat_session_id"),
        skip_turn_trigger: false
      )
    end

    ChatProposalOutcomeNotification.deliver!(chat_session, message.content, message: message)
  end

  def proposal_outcome_control_content(proposal, text:, outcome:)
    {
      "text" => text,
      "source" => ChatProposalOutcomeNotification::SOURCE,
      "outcome" => outcome.to_s,
      "acknowledgment" => ChatProposalOutcomeNotification.acknowledgment(proposal, outcome: outcome),
      "response_chat_session_id" => proposal.response_chat_session_id
    }.compact
  end
end
