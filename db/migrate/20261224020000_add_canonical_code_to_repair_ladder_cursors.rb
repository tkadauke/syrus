class AddCanonicalCodeToRepairLadderCursors < ActiveRecord::Migration[8.1]
  # A reclassified Problem continues the ladder scope of the code it was
  # reclassified from: its cursor row points at the scope that holds the rungs.
  def up
    return if column_exists?(:repair_ladder_cursors, :canonical_code)

    add_column :repair_ladder_cursors, :canonical_code, :string
  end

  def down
    remove_column :repair_ladder_cursors, :canonical_code if column_exists?(:repair_ladder_cursors, :canonical_code)
  end
end
