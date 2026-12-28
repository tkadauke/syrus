class AllowUnreportedReviewEvidenceModel < ActiveRecord::Migration[8.1]
  # A reviewer with no pinned model runs the account's default, and its model
  # is recorded once the CLI reports it, so evidence may be captured first.
  def up
    return unless column_exists?(:review_evidences, :model)

    change_column_null :review_evidences, :model, true
  end

  def down
    return unless column_exists?(:review_evidences, :model)

    execute "UPDATE review_evidences SET model = 'unknown' WHERE model IS NULL OR model = ''"
    change_column_null :review_evidences, :model, false
  end
end
