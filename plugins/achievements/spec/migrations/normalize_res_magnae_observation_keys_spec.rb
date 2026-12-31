require "rails_helper"
require Rails.root.join("db/migrate/20261226183247_normalize_res_magnae_observation_keys")

RSpec.describe NormalizeResMagnaeObservationKeys do
  subject(:migration) { described_class.new }

  it "merges historical and live identities and repairs progress idempotently" do
    Achievements::Progress.seed!(key: "epics_created", owner_key: "instance", event_keys: %w[7 epic.created:7 8], threshold: 100)
    expect(Achievements::Progress.find_by!(key: "epics_created", owner_key: "instance").value).to eq(3)

    2.times { migration.migrate(:up) }

    expect(Achievements::Observation.where(key: "epics_created", owner_key: "instance").order(:event_key).pluck(:event_key))
      .to eq(%w[epic.created:7 epic.created:8])
    expect(Achievements::Progress.find_by!(key: "epics_created", owner_key: "instance").value).to eq(2)
  end
end
