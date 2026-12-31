class AddPendingTurnsToChatProposalBatches < ActiveRecord::Migration[8.1]
  def up
    add_column :chat_proposal_batches, :pending_turns, :json unless column_exists?(:chat_proposal_batches, :pending_turns)
  end

  def down
    remove_column :chat_proposal_batches, :pending_turns if column_exists?(:chat_proposal_batches, :pending_turns)
  end
end
