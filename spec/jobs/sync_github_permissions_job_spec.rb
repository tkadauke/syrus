require "rails_helper"

RSpec.describe SyncGithubPermissionsJob do
  before do
    allow_any_instance_of(Installation).to receive(:fresh_token).and_return("ghs_test")
  end

  def collaborators(repository)
    "https://api.github.com/repos/#{repository.slug}/collaborators"
  end

  it "reads repository collaborators when the GitHub App is registered" do
    AppSetting.current.update!(github_app_id: 42)
    owner = Factories.user(github_handle: "owner-handle")
    repository = Factories.repository(user: owner, installation: Factories.installation(user: owner))
    request = stub_request(:get, collaborators(repository)).with(query: hash_including({})).to_return_json(body: [])

    described_class.perform_now

    expect(request).to have_been_requested.at_least_once
  end

  it "stamps repository membership mismatch fields when run from the scheduler" do
    AppSetting.current.update!(github_app_id: 42)
    owner = Factories.user(github_handle: "owner-handle")
    installation = Factories.installation(user: owner)
    repository = Factories.repository(user: owner, owner: "acme", name: "widgets", installation: installation)
    stub_request(:get, collaborators(repository)).with(query: hash_including({})).to_return_json(body: [])

    described_class.perform_now

    membership = repository.repository_memberships.find_by!(user: owner)
    expect(membership.reload).to have_attributes(
      github_permission_mismatch_reason: "not_a_github_collaborator",
      github_permission_mismatch_checked_at: be_present
    )
  end

  it "continues syncing after a repository has a transient connection failure" do
    AppSetting.current.update!(github_app_id: 42)
    owner = Factories.user(github_handle: "owner-handle")
    installation = Factories.installation(user: owner)
    first_repository = Factories.repository(user: owner, owner: "acme", name: "first", installation: installation)
    second_repository = Factories.repository(user: owner, owner: "acme", name: "second", installation: installation)
    failed = stub_request(:get, collaborators(first_repository)).with(query: hash_including({})).to_raise(Faraday::ConnectionFailed)
    stub_request(:get, collaborators(second_repository)).with(query: hash_including({})).to_return_json(body: [])

    expect { described_class.perform_now }.not_to raise_error

    expect(failed).to have_been_requested.at_least_once
    expect(second_repository.repository_memberships.find_by!(user: owner).github_permission_mismatch_checked_at).to be_present
  end

  it "no-ops when the GitHub App is not registered" do
    expect(GithubPermissionSyncer).not_to receive(:new)
    described_class.perform_now
  end
end
