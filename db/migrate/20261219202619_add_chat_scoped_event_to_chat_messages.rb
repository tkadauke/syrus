class AddChatScopedEventToChatMessages < ActiveRecord::Migration[8.1]
  def up
    add_reference :chat_messages, :chat_scoped_event, null: true, index: true, foreign_key: false unless column_exists?(:chat_messages, :chat_scoped_event_id)
  end

  def down
    remove_reference :chat_messages, :chat_scoped_event, index: true, foreign_key: false if column_exists?(:chat_messages, :chat_scoped_event_id)
  end
end
