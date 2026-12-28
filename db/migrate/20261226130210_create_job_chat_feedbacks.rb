class CreateJobChatFeedbacks < ActiveRecord::Migration[8.1]
  def up
    create_table :job_chat_feedbacks, if_not_exists: true do |t|
      t.references :job, null: false, foreign_key: false
      t.references :workflow, null: true, foreign_key: false
      t.text :feedback, null: false
      t.string :status, null: false
      t.datetime :applied_at
      t.datetime :cancellation_notified_at
      t.references :chat_session, null: true, foreign_key: false
      t.json :metadata

      t.timestamps
    end
  end

  def down
    drop_table :job_chat_feedbacks, if_exists: true
  end
end
