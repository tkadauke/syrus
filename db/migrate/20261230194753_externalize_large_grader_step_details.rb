# Moves two grader detail values that can grow large into step_detail_values,
# alongside grader output. MySQL 8 filesort carries every selected column, so
# one Step row larger than the sort buffer made every sorted read of its
# Workflow's Steps that matched it fail with "Out of sort memory". These keys
# reached 373-447 KB in production. Moving them is lossless: Step#details
# merges the side table back in. Safe to re-run; rows are found by key.
class ExternalizeLargeGraderStepDetails < ActiveRecord::Migration[8.1]
  KEYS = %w[ base_retry_result repeated_previous_grader_result ].freeze
  BATCH_SIZE = 200

  class MigrationStep < ActiveRecord::Base
    self.table_name = "steps"
  end

  class MigrationDetailValue < ActiveRecord::Base
    self.table_name = "step_detail_values"
  end

  def up
    reset
    candidates.in_batches(of: BATCH_SIZE) do |batch|
      batch.pluck(:id, :details).each do |id, raw|
        details = parse(raw)
        external = details.slice(*KEYS).compact
        next if external.empty?

        now = Time.current
        MigrationStep.transaction do
          external.each do |key, value|
            entry = MigrationDetailValue.find_or_initialize_by(step_id: id, key: key)
            entry.update!(value: JSON.generate(value), created_at: entry.created_at || now, updated_at: now)
          end
          MigrationStep.where(id: id).update_all(details: details.except(*KEYS))
        end
      end
    end
  end

  def down
    reset
    MigrationDetailValue.where(key: KEYS).find_each do |entry|
      step = MigrationStep.find_by(id: entry.step_id)
      if step
        step.update_columns(details: parse(step.details).merge(entry.key => JSON.parse(entry.value)))
      end
      entry.delete
    end
  end

  private

  def candidates
    MigrationStep.where(KEYS.map { "JSON_EXTRACT(details, '$.#{_1}') IS NOT NULL" }.join(" OR "))
  end

  def reset
    MigrationStep.reset_column_information
    MigrationDetailValue.reset_column_information
  end

  def parse(value)
    value.is_a?(String) ? JSON.parse(value) : value.to_h
  end
end
