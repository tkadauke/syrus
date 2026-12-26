class AddLeaseTokenToAchievementsReconciliations < ActiveRecord::Migration[8.1]
  def up
    add_column :achievements_reconciliations, :lease_token, :string unless column_exists?(:achievements_reconciliations, :lease_token)
  end

  def down
    remove_column :achievements_reconciliations, :lease_token if column_exists?(:achievements_reconciliations, :lease_token)
  end
end
