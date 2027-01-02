class AddReviewedVersionsToChatProposalBatches < ActiveRecord::Migration[8.1]
  def up
    add_column :chat_proposal_batches, :reviewed_versions, :json unless column_exists?(:chat_proposal_batches, :reviewed_versions)
  end

  def down
    remove_column :chat_proposal_batches, :reviewed_versions if column_exists?(:chat_proposal_batches, :reviewed_versions)
  end
end
