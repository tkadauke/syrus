require "rails_helper"

RSpec.describe RefreshRepoDefaultBranchSyrusYmlJob do
  it "refreshes the authorization-scoped snapshot on the polling queue" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user)
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    stub_repository_content(repository, files: { ".syrus.yml" => "prepare: []\n" })
    cache = RepoDefaultBranchSyrusYmlCache.new(repository: repository, user: user)
    expect(cache.lookup.result).to be_nil

    described_class.perform_now(repository.id, user.id)

    expect(cache.lookup.result).to be_loaded
    expect(described_class.queue_name).to eq("polling")
  end
end
