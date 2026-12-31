require "rails_helper"

RSpec.describe GitHistory::RepoPageTabs do
  let_it_be(:owner) { Factories.user }
  let_it_be(:collaborator) { Factories.user }
  let_it_be(:unrelated_user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }

  before { repository.repository_memberships.create!(user: collaborator, role: "read") }

  it "returns the Git History tab descriptor for the repository owner" do
    tabs = described_class.repo_page_tabs(repository: repository, user: owner)

    expect(tabs).to include(
      include(
        id: "git_history.git_history",
        label: "Git History",
        label_key: "git_history:nav_git_history",
        path: "/repositories/#{repository.id}/plugin/git_history",
        component: "git_history/GitHistory",
        order: 40
      )
    )
  end

  it "returns the tab descriptor for a RepositoryMembership collaborator" do
    tabs = described_class.repo_page_tabs(repository: repository, user: collaborator)

    expect(tabs.map { |tab| tab[:id] }).to include("git_history.git_history")
  end

  it "returns no tabs for a user with no relationship to the repository" do
    tabs = described_class.repo_page_tabs(repository: repository, user: unrelated_user)

    expect(tabs).to eq([])
  end
end
