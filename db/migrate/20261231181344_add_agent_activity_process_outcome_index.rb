# Agent Activity's status filters and its Failed folder count find the agents
# whose latest agent process ended a given way. This index lets them start
# from the processes with that outcome and read them from the index alone.
class AddAgentActivityProcessOutcomeIndex < ActiveRecord::Migration[8.1]
  INDEX_NAME = "idx_spawned_processes_agent_activity_outcome".freeze
  COLUMNS = [ :kind, :outcome, :agent_id, :started_at, :id ].freeze

  def up
    add_index :spawned_processes, COLUMNS, name: INDEX_NAME unless index_exists?(:spawned_processes, COLUMNS, name: INDEX_NAME)
  end

  def down
    remove_index :spawned_processes, name: INDEX_NAME if index_exists?(:spawned_processes, COLUMNS, name: INDEX_NAME)
  end
end
