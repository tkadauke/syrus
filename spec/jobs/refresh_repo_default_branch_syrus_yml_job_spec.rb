require "rails_helper"

RSpec.describe RefreshRepoDefaultBranchSyrusYmlJob do
  it "refreshes the authorization-scoped snapshot on the polling queue" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user)
    resolver = instance_double(RepoDefaultBranchSyrusYml, resolve: true)
    allow(RepoDefaultBranchSyrusYml).to receive(:new).with(repository: repository, user: user).and_return(resolver)

    described_class.perform_now(repository.id, user.id)

    expect(resolver).to have_received(:resolve)
    expect(described_class.queue_name).to eq("polling")
  end
end
