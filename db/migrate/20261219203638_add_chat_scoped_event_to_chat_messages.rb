class AddChatScopedEventToChatMessages < ActiveRecord::Migration[8.1]
  def up
    add_reference :chat_messages, :chat_scoped_event, null: true, index: false, foreign_key: false unless column_exists?(:chat_messages, :chat_scoped_event_id)
    add_reference :chat_messages, :chat_turn_message, null: true, index: false, foreign_key: false unless column_exists?(:chat_messages, :chat_turn_message_id)
    add_index :chat_messages, [ :chat_scoped_event_id, :chat_turn_message_id ], name: "idx_chat_messages_scoped_event_turn" unless index_exists?(:chat_messages, [ :chat_scoped_event_id, :chat_turn_message_id ], name: "idx_chat_messages_scoped_event_turn")
  end

  def down
    remove_index :chat_messages, name: "idx_chat_messages_scoped_event_turn" if index_exists?(:chat_messages, name: "idx_chat_messages_scoped_event_turn")
    remove_reference :chat_messages, :chat_turn_message if column_exists?(:chat_messages, :chat_turn_message_id)
    remove_reference :chat_messages, :chat_scoped_event if column_exists?(:chat_messages, :chat_scoped_event_id)
  end
end
