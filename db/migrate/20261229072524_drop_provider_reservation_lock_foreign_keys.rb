class DropProviderReservationLockForeignKeys < ActiveRecord::Migration[8.1]
  # CreateProviderReservationLocks first shipped with a database constraint on
  # its user reference, against the no-database-foreign-keys policy, and ran on
  # deployed instances before that was caught. The migration itself no longer
  # adds it; this removes the one it already created. Idempotent: a fresh
  # install has none to remove.
  def up
    return unless table_exists?(:provider_reservation_locks)

    foreign_keys(:provider_reservation_locks).each do |foreign_key|
      remove_foreign_key :provider_reservation_locks, name: foreign_key.name
    end
  end

  def down
    # Intentionally irreversible. Syrus does not use database-level foreign keys.
  end
end
