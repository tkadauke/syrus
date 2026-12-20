class AddChatScopedEventToChatAgentQuestions < ActiveRecord::Migration[8.1]
  def change
    add_reference :chat_agent_questions, :chat_scoped_event, null: true, foreign_key: false unless column_exists?(:chat_agent_questions, :chat_scoped_event_id)
  end
end
