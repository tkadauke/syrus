class AddFireRetryAtToChatWakeups < ActiveRecord::Migration[8.1]
  def change
    add_column :chat_wakeups, :fire_retry_at, :datetime, precision: 6 unless column_exists?(:chat_wakeups, :fire_retry_at)
  end
end
