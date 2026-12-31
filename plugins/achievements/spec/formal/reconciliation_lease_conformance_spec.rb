require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Achievements reconciliation lease model conformance", :ci_only do
  self.use_transactional_tests = false

  let(:version) { "lease-conformance-#{SecureRandom.hex(6)}" }
  let(:now) { Time.utc(2026, 12, 26, 12) }

  it "does not let an expired lease holder revert a completed takeover" do
    first_claimed = Queue.new
    takeover_completed = Queue.new
    definitions = %w[first second third].map do |name|
      Achievements::Registry.default.fetch("honor.genesis").with(key: "lease.#{name}")
    end
    registry = Achievements::Registry.new(definitions)
    allow(Achievements).to receive(:enabled?).and_return(true)

    cleanup = -> { Achievements::Reconciliation.where(catalog_version: version).delete_all }
    workers = [
      lambda do |barrier|
        marker = Achievements::Reconciliation.for_version(version)
        expect(marker.claim!(now: now - 1.hour)).to be(true)
        expect(marker.record_progress!(definitions.first.key, [], now: now - 1.hour)).to be(true)
        first_claimed << true
        barrier.wait(:takeover)
        takeover_completed.pop
        marker.release!(now: now - 30.minutes)
      end,
      lambda do |barrier|
        first_claimed.pop
        barrier.wait(:takeover)
        outcome = Achievements::Historical::Reconciler.call(version:, registry:, now:)
        expect(outcome.status).to eq(:completed)
        takeover_completed << true
      end
    ]

    run_concurrent_writers(workers, cleanup:, timeout: 60, barrier_timeout: 60) do
      marker = Achievements::Reconciliation.find_by!(catalog_version: version)
      expect(marker)
        .to have_attributes(state: "completed", completed_at: now, lease_expires_at: nil)
      expect(marker.completed_key_list).to match_array(definitions.map(&:key))
    end
  end

  it "does not let an expired lease holder renew another worker's lease" do
    first_claimed = Queue.new
    takeover_claimed = Queue.new
    stale_renewed = Queue.new

    cleanup = -> { Achievements::Reconciliation.where(catalog_version: version).delete_all }
    workers = [
      lambda do |barrier|
        marker = Achievements::Reconciliation.for_version(version)
        expect(marker.claim!(now: now - 1.hour)).to be(true)
        first_claimed << true
        barrier.wait(:takeover)
        takeover_claimed.pop
        expect(marker.renew!(now: now + 1.minute)).to be(false)
        stale_renewed << true
      end,
      lambda do |barrier|
        first_claimed.pop
        marker = Achievements::Reconciliation.for_version(version)
        barrier.wait(:takeover)
        expect(marker.claim!(now:)).to be(true)
        lease = marker.slice(:lease_token, :lease_expires_at)
        takeover_claimed << true
        stale_renewed.pop
        expect(marker.reload.slice(:lease_token, :lease_expires_at)).to eq(lease)
        expect(marker.complete!(now:)).to be(true)
      end
    ]

    run_concurrent_writers(workers, cleanup:, timeout: 60, barrier_timeout: 60) do
      expect(Achievements::Reconciliation.find_by!(catalog_version: version).state).to eq("completed")
    end
  end
end
