class AddLiveDeliveryToChatScopedEvents < ActiveRecord::Migration[8.1]
  def up
    add_column :chat_scoped_events, :delivery_kind, :string unless column_exists?(:chat_scoped_events, :delivery_kind)
    add_reference :chat_scoped_events, :chat_wakeup, null: true, foreign_key: false unless column_exists?(:chat_scoped_events, :chat_wakeup_id)
    add_column :chat_scoped_events, :dismissed_at, :datetime unless column_exists?(:chat_scoped_events, :dismissed_at)
    add_column :chat_scoped_events, :dismissal_reason, :text unless column_exists?(:chat_scoped_events, :dismissal_reason)
    add_column :chat_scoped_events, :delivery_error, :text unless column_exists?(:chat_scoped_events, :delivery_error)
  end

  def down
    remove_column :chat_scoped_events, :delivery_error if column_exists?(:chat_scoped_events, :delivery_error)
    remove_column :chat_scoped_events, :dismissal_reason if column_exists?(:chat_scoped_events, :dismissal_reason)
    remove_column :chat_scoped_events, :dismissed_at if column_exists?(:chat_scoped_events, :dismissed_at)
    remove_reference :chat_scoped_events, :chat_wakeup if column_exists?(:chat_scoped_events, :chat_wakeup_id)
    remove_column :chat_scoped_events, :delivery_kind if column_exists?(:chat_scoped_events, :delivery_kind)
  end
end
