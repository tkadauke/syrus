class AddCodingRelayRecoveryToChatSessions < ActiveRecord::Migration[8.1]
  def change
    add_column :chat_sessions, :coding_relay_refresh_status, :string unless column_exists?(:chat_sessions, :coding_relay_refresh_status)
    add_column :chat_sessions, :coding_relay_refresh_attempt, :integer, default: 0, null: false unless column_exists?(:chat_sessions, :coding_relay_refresh_attempt)
    add_column :chat_sessions, :coding_relay_refresh_started_at, :datetime unless column_exists?(:chat_sessions, :coding_relay_refresh_started_at)
    add_column :chat_sessions, :coding_relay_refresh_finished_at, :datetime unless column_exists?(:chat_sessions, :coding_relay_refresh_finished_at)
    add_column :chat_sessions, :coding_relay_refresh_failure, :text unless column_exists?(:chat_sessions, :coding_relay_refresh_failure)
  end
end
