class PreserveDeletedCoworkerChatIdentity < ActiveRecord::Migration[8.1]
  def change
    change_column_null :coworker_chats, :coworker_id, true
    add_column :coworker_chats, :archived_coworker_name, :string unless column_exists?(:coworker_chats, :archived_coworker_name)
    add_column :coworker_chats, :archived_coworker_handle, :string unless column_exists?(:coworker_chats, :archived_coworker_handle)
    add_column :coworker_chats, :archived_coworker_accent_hex, :string unless column_exists?(:coworker_chats, :archived_coworker_accent_hex)
    add_column :coworker_chats, :archived_coworker_avatar_key, :string unless column_exists?(:coworker_chats, :archived_coworker_avatar_key)
    add_index :coworker_chats, :archived_coworker_handle unless index_exists?(:coworker_chats, :archived_coworker_handle)
  end
end
