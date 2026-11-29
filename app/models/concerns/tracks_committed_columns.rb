# Accumulates the columns saved across a transaction so `after_commit`
# callbacks can tell what actually changed.
#
# `saved_changes` inside `after_commit` only describes the *last* save, so a
# state change followed by a touch in the same transaction would look like a
# touch-only commit. A no-op `save!` also runs `after_commit`, with nothing
# changed at all. `committed_columns` sees through both: it returns the union
# of every saved column since the last commit (or `:destroyed`), and nil for a
# commit that changed nothing.
module TracksCommittedColumns
  extend ActiveSupport::Concern

  included do
    after_save :accumulate_committed_columns
    after_destroy { @committed_columns = :destroyed }
  end

  # Read inside an after_commit callback. Every after_commit on the record
  # sees the same value. Cleared from `committed!`/`rolledback!` (as in
  # RecordsStateTransitions) because those run the commit callbacks, so the
  # clear lands after all of them regardless of callback ordering.
  def committed_columns
    @committed_columns.presence
  end

  def committed!(...)
    super
  ensure
    @committed_columns = nil
  end

  def rolledback!(...)
    super
  ensure
    @committed_columns = nil
  end

  private

  def accumulate_committed_columns
    return if @committed_columns == :destroyed

    (@committed_columns ||= Set.new).merge(saved_changes.keys)
  end
end
