require "rails_helper"

RSpec.describe ForkSyncService do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:upstream) { Factories.repository(user: user, owner: "upstream-org", name: "project") }
  let_it_be(:fork_repo) do
    Factories.repository(user: user, owner: "fork-user", name: "project", upstream_repository: upstream)
  end

  def stub_merge(status)
    stub_request(:post, "https://api.github.com/repos/#{fork_repo.slug}/merge-upstream")
      .with(body: { branch: fork_repo.default_branch })
      .to_return(status: status, headers: { "Content-Type" => "application/json" },
                 body: { merge_type: "fast-forward", base_branch: "main", message: "ok" }.to_json)
  end

  it "merges upstream into the fork's default branch and reports the merge type" do
    stub_merge(200)

    result = described_class.call(repository: fork_repo)

    expect(result).to be_synced
    expect(result.merge_type).to eq("fast-forward")
  end

  it "returns :not_syncable for a repository without an in-instance upstream" do
    plain = Factories.repository(user: user, owner: "solo", name: "app")

    result = described_class.call(repository: plain)

    expect(result.status).to eq(:not_syncable)
    expect(result).not_to be_synced
    expect(WebMock).not_to have_requested(:post, %r{/merge-upstream\z})
  end

  it "maps a merge conflict to :conflict without raising" do
    stub_merge(409)

    result = described_class.call(repository: fork_repo)

    expect(result.status).to eq(:conflict)
  end

  it "maps a non-syncable GitHub response (422) to :not_syncable" do
    stub_merge(422)

    result = described_class.call(repository: fork_repo)

    expect(result.status).to eq(:not_syncable)
  end
end
