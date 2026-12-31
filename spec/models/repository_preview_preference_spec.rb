require "rails_helper"

RSpec.describe RepositoryPreviewPreference do
  let_it_be(:user) { Factories.user }
  let(:other) { Factories.user(email_address: "other@example.com") }
  let_it_be(:repository) { Factories.repository(user: user) }

  it "defaults to asking when the user never configured the repository" do
    expect(described_class.mode_for(user, repository)).to eq("ask")
    expect(described_class.effective_mode(user, repository)).to be_nil
  end

  it "is owned per user and repository" do
    described_class.create!(user: user, repository: repository, mode: "interactive")

    expect(described_class.mode_for(user, repository)).to eq("interactive")
    expect(described_class.mode_for(other, repository)).to eq("ask")
    expect(described_class.new(user: user, repository: repository, mode: "static")).not_to be_valid
  end

  it "rejects unknown modes" do
    expect(described_class.new(user: user, repository: repository, mode: "trusted")).not_to be_valid
  end

  it "lets a per-preview override beat the default and ignores non-concrete overrides" do
    described_class.create!(user: user, repository: repository, mode: "static")

    expect(described_class.effective_mode(user, repository)).to eq("static")
    expect(described_class.effective_mode(user, repository, override: "interactive")).to eq("interactive")
    expect(described_class.effective_mode(user, repository, override: "ask")).to eq("static")
    expect(described_class.effective_mode(user, repository, override: "bogus")).to eq("static")
  end
end
