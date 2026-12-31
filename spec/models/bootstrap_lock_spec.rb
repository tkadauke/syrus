require "rails_helper"

RSpec.describe BootstrapLock do
  describe ".fetch!" do
    it "creates the lock row the first time it is asked for" do
      expect { described_class.fetch!("spec-lock") }
        .to change { described_class.where(name: "spec-lock").count }.from(0).to(1)
    end

    # Every caller after the first asks for a row that already exists. Trying
    # the insert first made each of them fail a unique-index INSERT and roll
    # back a savepoint to get that row.
    it "returns an existing lock without trying to write one" do
      existing = described_class.fetch!("spec-lock")
      writes = []
      callback = lambda do |*, payload|
        writes << payload[:sql] if payload[:sql].match?(/\A\s*(INSERT|UPDATE|DELETE|SAVEPOINT|ROLLBACK|RELEASE)/i)
      end

      fetched = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.fetch!("spec-lock")
      end

      expect(fetched).to eq(existing)
      expect(writes).to eq([]), "fetching an existing lock wrote:\n#{writes.join("\n")}"
    end
  end
end
