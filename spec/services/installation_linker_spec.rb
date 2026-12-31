require "rails_helper"

RSpec.describe InstallationLinker do
  let_it_be(:user) { Factories.user }

  describe ".find_for_owner" do
    it "returns nil for a blank owner" do
      expect(described_class.find_for_owner(nil)).to be_nil
      expect(described_class.find_for_owner("")).to be_nil
    end

    it "returns the active installation matching the owner (case-insensitive)" do
      installation = Factories.installation(user: user, account_login: "Acme")

      expect(described_class.find_for_owner("acme")).to eq(installation)
      expect(described_class.find_for_owner("ACME")).to eq(installation)
    end

    it "returns nil when the installation has been removed" do
      Factories.installation(user: user, account_login: "acme", removed_at: 1.day.ago)

      expect(described_class.find_for_owner("acme")).to be_nil
    end

    it "returns nil when no installation exists for the owner" do
      expect(described_class.find_for_owner("unknown-org")).to be_nil
    end
  end

  describe ".find_for_repository" do
    it "covers every repository for an all-repositories installation" do
      installation = Factories.installation(user: user, account_login: "acme", repository_selection: "all")
      repository = Factories.repository(user: user, owner: "acme", github_repository_id: 42)

      expect(described_class.find_for_repository(repository)).to eq(installation)
    end

    it "only covers selected repository ids for a selected installation" do
      installation = Factories.installation(user: user, account_login: "acme", repository_selection: "selected", selected_repository_ids: [ 42 ])
      covered = Factories.repository(user: user, owner: "acme", name: "covered", github_repository_id: 42)
      uncovered = Factories.repository(user: user, owner: "acme", name: "uncovered", github_repository_id: 43)

      expect(described_class.find_for_repository(covered)).to eq(installation)
      expect(described_class.find_for_repository(uncovered)).to be_nil
    end
  end

  describe ".link_repositories_for" do
    it "sets installation_id on all repositories matching the installation's account_login" do
      installation = Factories.installation(user: user, account_login: "acme")
      repo1 = Factories.repository(user: user, owner: "acme")
      repo2 = Factories.repository(user: user, owner: "acme")
      other = Factories.repository(user: user, owner: "other-org")

      described_class.link_repositories_for(installation)

      expect(repo1.reload.installation).to eq(installation)
      expect(repo2.reload.installation).to eq(installation)
      expect(other.reload.installation).to be_nil
    end

    it "is case-insensitive when matching repository owner to account_login" do
      installation = Factories.installation(user: user, account_login: "Acme")
      repo = Factories.repository(user: user, owner: "acme")

      described_class.link_repositories_for(installation)

      expect(repo.reload.installation).to eq(installation)
    end

    it "does not rewrite repositories already linked to the installation" do
      installation = Factories.installation(user: user, account_login: "acme")
      repo = Factories.repository(user: user, owner: "acme", installation: installation)
      updated_at = 1.hour.ago
      repo.update_columns(updated_at: updated_at)

      described_class.link_repositories_for(installation)

      expect(repo.reload.updated_at.to_i).to eq(updated_at.to_i)
    end

    it "links only repositories granted to a selected installation" do
      installation = Factories.installation(user: user, account_login: "acme", repository_selection: "selected", selected_repository_ids: [ 42 ])
      covered = Factories.repository(user: user, owner: "acme", name: "covered", github_repository_id: 42)
      uncovered = Factories.repository(user: user, owner: "acme", name: "uncovered", github_repository_id: 43, installation: installation)

      described_class.link_repositories_for(installation)

      expect(covered.reload.installation).to eq(installation)
      expect(uncovered.reload.installation).to be_nil
    end
  end

  describe ".unlink_repositories_for" do
    it "clears installation_id from all repositories belonging to the installation" do
      installation = Factories.installation(user: user, account_login: "acme")
      repo1 = Factories.repository(user: user, owner: "acme", installation: installation)
      repo2 = Factories.repository(user: user, owner: "acme", installation: installation)
      other_installation = Factories.installation(user: user, account_login: "other-org")
      other_repo = Factories.repository(user: user, owner: "other-org", installation: other_installation)

      described_class.unlink_repositories_for(installation)

      expect(repo1.reload.installation).to be_nil
      expect(repo2.reload.installation).to be_nil
      expect(other_repo.reload.installation).to eq(other_installation)
    end

    it "does not rewrite repositories already unlinked from the installation" do
      installation = Factories.installation(user: user, account_login: "acme")
      repo = Factories.repository(user: user, owner: "acme", installation: nil)
      updated_at = 1.hour.ago
      repo.update_columns(installation_id: nil, updated_at: updated_at)

      described_class.unlink_repositories_for(installation)

      expect(repo.reload.updated_at.to_i).to eq(updated_at.to_i)
    end
  end
end
