class AddArchivedThroughMessageIdToChatSessions < ActiveRecord::Migration[8.1]
  def up
    add_column :chat_sessions, :archived_through_message_id, :bigint unless column_exists?(:chat_sessions, :archived_through_message_id)
  end

  def down
    remove_column :chat_sessions, :archived_through_message_id if column_exists?(:chat_sessions, :archived_through_message_id)
  end
end
