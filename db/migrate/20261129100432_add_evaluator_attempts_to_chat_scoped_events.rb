class AddEvaluatorAttemptsToChatScopedEvents < ActiveRecord::Migration[8.1]
  def up
    add_column :chat_scoped_events, :evaluator_attempts, :integer, default: 0, null: false unless column_exists?(:chat_scoped_events, :evaluator_attempts)
  end

  def down
    remove_column :chat_scoped_events, :evaluator_attempts if column_exists?(:chat_scoped_events, :evaluator_attempts)
  end
end
