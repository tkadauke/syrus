class AddStructuredReasonCodes < ActiveRecord::Migration[8.1]
  def up
    add_column :auto_retry_attempts, :skipped_reason_code, :string unless column_exists?(:auto_retry_attempts, :skipped_reason_code)
    add_column :chat_pending_actions, :execution_error_code, :string unless column_exists?(:chat_pending_actions, :execution_error_code)
    execute <<~SQL.squish
      UPDATE auto_retry_attempts
      SET skipped_reason_code = CASE
        WHEN skipped_reason LIKE 'That agent is not available%' THEN 'agent_unavailable'
        WHEN skipped_reason LIKE 'Claude appears degraded%' THEN 'claude_degraded'
        WHEN skipped_reason LIKE 'Codex appears degraded%' THEN 'codex_degraded'
        WHEN skipped_reason LIKE 'job is terminal%' THEN 'job_terminal'
        WHEN skipped_reason LIKE 'source workflow was already superseded%' THEN 'source_workflow_superseded'
        WHEN skipped_reason LIKE 'failure classification changed%' THEN 'failure_classification_changed'
        WHEN skipped_reason LIKE 'default provider changed%' THEN 'default_provider_changed'
        WHEN skipped_reason LIKE 'branch divergence recovered%' THEN 'branch_divergence_recovered'
        WHEN skipped_reason LIKE 'job branch was rewritten%' THEN 'branch_rewritten'
        WHEN skipped_reason LIKE 'source step superseded by a later loop iteration%' THEN 'source_step_superseded'
        WHEN skipped_reason LIKE 'source step already recovered%' THEN 'source_step_recovered'
        WHEN skipped_reason LIKE 'failure is not retryable%' THEN 'not_retryable'
      END
      WHERE skipped_reason IS NOT NULL AND skipped_reason_code IS NULL
    SQL
    execute <<~SQL.squish
      UPDATE chat_pending_actions
      SET execution_error_code = 'ChatPendingAction::ConfirmationStalled'
      WHERE execution_error LIKE 'ChatPendingAction::ConfirmationStalled:%'
        AND execution_error_code IS NULL
    SQL
  end

  def down
    remove_column :auto_retry_attempts, :skipped_reason_code if column_exists?(:auto_retry_attempts, :skipped_reason_code)
    remove_column :chat_pending_actions, :execution_error_code if column_exists?(:chat_pending_actions, :execution_error_code)
  end
end
