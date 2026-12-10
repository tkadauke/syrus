class CreateChatLoops < ActiveRecord::Migration[8.1]
  def up
    create_table :chat_loops, if_not_exists: true do |t|
      t.references :chat_session, null: false, foreign_key: false
      t.references :user, null: false, foreign_key: false
      t.text :prompt, null: false
      t.string :cadence, null: false
      t.integer :interval_seconds
      t.string :status, null: false
      t.string :active_slot
      t.datetime :next_fire_at
      t.datetime :expires_at, null: false
      t.datetime :paused_at
      t.datetime :stopped_at
      t.datetime :completed_at
      t.datetime :last_fired_at
      t.boolean :pending_iteration, null: false, default: false
      t.boolean :turn_in_flight, null: false, default: false
      t.integer :iteration_count, null: false, default: 0
      t.integer :max_iterations, null: false, default: 10_000
      t.string :terminal_reason
      t.timestamps
    end

    add_index :chat_loops, %i[chat_session_id active_slot], unique: true unless index_exists?(:chat_loops, %i[chat_session_id active_slot])
    add_index :chat_loops, %i[status next_fire_at] unless index_exists?(:chat_loops, %i[status next_fire_at])
  end

  def down
    drop_table :chat_loops if table_exists?(:chat_loops)
  end
end
