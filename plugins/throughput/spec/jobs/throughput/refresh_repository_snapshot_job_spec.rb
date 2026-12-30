require "rails_helper"

RSpec.describe Throughput::RefreshRepositorySnapshotJob do
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }

  before { allow(Rails).to receive(:cache).and_return(cache) }

  it "runs refreshes on the plugin queue" do
    expect(described_class.new.queue_name).to eq("plugin_throughput")
  end

  it "refreshes an active repository" do
    repository = Factories.repository
    described_class.perform_now(repository.id)

    snapshot = Throughput::RepositorySnapshot.new(repository: repository)
    expect(snapshot).not_to be_refresh_needed
    expect(snapshot.read).to include(repository_id: repository.id, cache_status: "fresh", windows: be_present)
  end

  it "refreshes an active repository even when issue polling is disabled" do
    repository = Factories.repository
    repository.update!(polling_enabled: false)
    described_class.perform_now(repository.id)

    snapshot = Throughput::RepositorySnapshot.new(repository: repository)
    expect(snapshot).not_to be_refresh_needed
    expect(snapshot.read).to include(repository_id: repository.id, cache_status: "fresh", windows: be_present)
  end
end
