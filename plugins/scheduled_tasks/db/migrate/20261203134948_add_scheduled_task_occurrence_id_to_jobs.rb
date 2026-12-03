class AddScheduledTaskOccurrenceIdToJobs < ActiveRecord::Migration[8.1]
  def up
    add_column :jobs, :scheduled_task_occurrence_id, :integer unless column_exists?(:jobs, :scheduled_task_occurrence_id)
    return if index_exists?(:jobs, :scheduled_task_occurrence_id, unique: true)

    add_index :jobs, :scheduled_task_occurrence_id, unique: true,
              name: "index_jobs_on_scheduled_task_occurrence_id"
  end

  def down
    remove_index :jobs, name: "index_jobs_on_scheduled_task_occurrence_id", if_exists: true
    remove_column :jobs, :scheduled_task_occurrence_id, if_exists: true
  end
end
