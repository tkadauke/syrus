class PreserveDeletedCoworkerChatIdentity < ActiveRecord::Migration[8.1]
  def change
    change_column_null :coworker_chats, :coworker_id, true
    add_column :coworker_chats, :archived_coworker_name, :string
    add_column :coworker_chats, :archived_coworker_handle, :string
    add_column :coworker_chats, :archived_coworker_accent_hex, :string
    add_column :coworker_chats, :archived_coworker_avatar_key, :string
    add_index :coworker_chats, :archived_coworker_handle
  end
end
