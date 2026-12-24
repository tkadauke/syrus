class AddProbeWaitsAndRepositoryConfigIssues < ActiveRecord::Migration[8.1]
  # A wait on a typed probe is recorded on the attempt that waits: which probe,
  # and since when, so the wait is bounded in time.
  def up
    add_column :auto_retry_attempts, :probe_wait, :string, limit: 40 unless column_exists?(:auto_retry_attempts, :probe_wait)
    add_column :auto_retry_attempts, :probe_wait_started_at, :datetime unless column_exists?(:auto_retry_attempts, :probe_wait_started_at)

    unless table_exists?(:repository_config_issues)
      create_table :repository_config_issues do |t|
        t.references :repository, null: false, foreign_key: false, index: false
        t.string :kind, null: false, limit: 40
        t.string :state, null: false, limit: 16, default: "open"
        t.json :evidence
        t.datetime :detected_at
        t.datetime :last_probed_at
        t.datetime :cleared_at
        t.string :last_probe_code, limit: 60
        t.timestamps
      end
    end

    # Ensured independently of the table: MySQL DDL is not transactional, so an
    # interrupted first run can leave the table without its unique index.
    return if index_exists?(:repository_config_issues, %i[repository_id kind], name: "idx_repository_config_issues_kind")

    add_index :repository_config_issues, %i[repository_id kind], unique: true, name: "idx_repository_config_issues_kind"
  end

  def down
    drop_table :repository_config_issues if table_exists?(:repository_config_issues)
    remove_column :auto_retry_attempts, :probe_wait_started_at if column_exists?(:auto_retry_attempts, :probe_wait_started_at)
    remove_column :auto_retry_attempts, :probe_wait if column_exists?(:auto_retry_attempts, :probe_wait)
  end
end
