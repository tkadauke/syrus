class RepairLadderCursorsAndSkipDisposition < ActiveRecord::Migration[8.1]
  # The skip reasons the retry budget used to exempt by matching the reason's
  # text. The match is done once here, to classify rows written before the
  # structured column existed; nothing reads the text afterwards.
  LEGACY_WAIT_PREFIXES = [
    "That agent is not available",
    "Claude appears degraded",
    "Codex appears degraded",
    "job is terminal",
    "source workflow was already superseded",
    "failure classification changed",
    "default provider changed",
    "branch divergence recovered",
    "job branch was rewritten",
    "source step superseded by a later loop iteration",
    "source step already recovered"
  ].freeze

  def up
    unless table_exists?(:repair_ladder_cursors)
      create_table :repair_ladder_cursors, if_not_exists: true do |t|
        t.references :job, null: false, foreign_key: false, index: false
        t.string :agent_provider, null: false
        t.string :problem_code, null: false
        t.integer :rung_index, null: false, default: 0
        t.integer :waits_used, null: false, default: 0
        t.timestamps
      end
      unless index_exists?(:repair_ladder_cursors, %i[job_id agent_provider problem_code], name: "idx_repair_ladder_cursors_scope")
        add_index :repair_ladder_cursors, %i[job_id agent_provider problem_code],
                  unique: true, name: "idx_repair_ladder_cursors_scope"
      end
    end

    unless column_exists?(:auto_retry_attempts, :skip_disposition)
      add_column :auto_retry_attempts, :skip_disposition, :string, limit: 16
      backfill_skip_disposition
    end
  end

  def down
    remove_column :auto_retry_attempts, :skip_disposition if column_exists?(:auto_retry_attempts, :skip_disposition)
    drop_table :repair_ladder_cursors if table_exists?(:repair_ladder_cursors)
  end

  private

  def backfill_skip_disposition
    attempts = connection.quote_table_name(:auto_retry_attempts)
    wait_clause = LEGACY_WAIT_PREFIXES.map { |prefix| "skipped_reason LIKE #{connection.quote("#{prefix}%")}" }.join(" OR ")
    execute("UPDATE #{attempts} SET skip_disposition = 'wait' WHERE skipped_reason IS NOT NULL AND (#{wait_clause})")
    execute("UPDATE #{attempts} SET skip_disposition = 'charged' WHERE skipped_reason IS NOT NULL AND skip_disposition IS NULL")
  end
end
