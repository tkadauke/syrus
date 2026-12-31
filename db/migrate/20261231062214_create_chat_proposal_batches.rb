class CreateChatProposalBatches < ActiveRecord::Migration[8.1]
  def change
    create_table :chat_proposal_batches, if_not_exists: true do |t|
      t.references :chat_session, null: false, foreign_key: false
      t.references :user, null: false, foreign_key: false
      t.string :request_key, null: false, limit: 64
      t.boolean :route_to_backlog, null: false
      t.json :proposal_ids, null: false
      t.json :results, null: false
      t.datetime :completed_at
      t.timestamps
      t.index [ :user_id, :chat_session_id, :request_key ], unique: true, name: "idx_proposal_batch_request"
    end
  end
end
