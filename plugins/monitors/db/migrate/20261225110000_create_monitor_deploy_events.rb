# Deploy detection. A target remembers the revision it was last seen at, and a
# change of revision (read from the target's revision source, or announced by a
# deploy pipeline) is recorded as an immutable deploy event.
class CreateMonitorDeployEvents < ActiveRecord::Migration[8.1]
  def change
    create_table :monitors_deploy_events, if_not_exists: true do |t|
      t.references :target, null: false, index: false
      t.string :old_revision
      t.string :new_revision, null: false
      # "detected" (the scheduler read a changed revision) or "announced" (a
      # deploy pipeline said so).
      t.string :source, null: false
      t.datetime :occurred_at, null: false
      t.timestamps
    end
    add_index :monitors_deploy_events, %i[target_id occurred_at], name: "idx_monitors_deploy_events_by_target", if_not_exists: true

    unless column_exists?(:monitors_targets, :observed_revision)
      add_column :monitors_targets, :observed_revision, :string
    end
    unless column_exists?(:monitors_targets, :observed_revision_at)
      add_column :monitors_targets, :observed_revision_at, :datetime
    end
  end
end
