require "rails_helper"
require Rails.root.join("db/migrate/20261229072524_drop_provider_reservation_lock_foreign_keys")

# CreateProviderReservationLocks first created a database-level foreign key,
# against the policy; deployed instances still carry it.
RSpec.describe DropProviderReservationLockForeignKeys, :ci_only do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }

  after do
    connection.foreign_keys(:provider_reservation_locks).each do |key|
      connection.remove_foreign_key(:provider_reservation_locks, name: key.name)
    end
  end

  it "removes the foreign key an instance already has, and is safe to run again" do
    connection.add_foreign_key(:provider_reservation_locks, :users)

    described_class.new.up

    expect(connection.foreign_keys(:provider_reservation_locks)).to be_empty
    expect { described_class.new.up }.not_to raise_error
  end
end
