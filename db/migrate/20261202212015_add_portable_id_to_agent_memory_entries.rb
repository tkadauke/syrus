class AddPortableIdToAgentMemoryEntries < ActiveRecord::Migration[8.1]
  def change
    add_column :agent_memory_entries, :portable_id, :string unless column_exists?(:agent_memory_entries, :portable_id)

    reversible do |direction|
      direction.up do
        entry = Class.new(ActiveRecord::Base) do
          self.table_name = "agent_memory_entries"
        end
        entry.reset_column_information
        entry.where(portable_id: nil).find_each { |record| record.update_columns(portable_id: SecureRandom.uuid) }
        change_column_null :agent_memory_entries, :portable_id, false
      end
    end

    add_index :agent_memory_entries, :portable_id, unique: true unless index_exists?(:agent_memory_entries, :portable_id)
  end
end
