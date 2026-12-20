class AddDeadlineAtToLocalToolCalls < ActiveRecord::Migration[8.1]
  def up
    add_column :local_tool_calls, :deadline_at, :datetime unless column_exists?(:local_tool_calls, :deadline_at)
  end

  def down
    remove_column :local_tool_calls, :deadline_at if column_exists?(:local_tool_calls, :deadline_at)
  end
end
