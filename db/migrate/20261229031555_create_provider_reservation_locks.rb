class CreateProviderReservationLocks < ActiveRecord::Migration[8.1]
  def up
    create_table :provider_reservation_locks, if_not_exists: true do |t|
      t.references :user, null: false, foreign_key: false, index: { unique: true }
      t.timestamps
    end

    # Every existing user gets a row now, so a reservation never has to insert
    # one inside a caller's transaction.
    execute <<~SQL.squish
      INSERT INTO provider_reservation_locks (user_id, created_at, updated_at)
      SELECT users.id, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP FROM users
      WHERE NOT EXISTS (SELECT 1 FROM provider_reservation_locks l WHERE l.user_id = users.id)
    SQL
  end

  def down
    drop_table :provider_reservation_locks, if_exists: true
  end
end
