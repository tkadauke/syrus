require "rails_helper"

RSpec.describe SourceControl::GithubOperations do
  let_it_be(:user) { Factories.user(github_token: "ghp_user") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  it "identifies GitHub repositories by slug shape" do
    expect(described_class.provider_key).to eq("github")
    expect(described_class.display_name).to eq("GitHub")
    expect(described_class.available_for?(repository)).to be(true)
  end

  it "builds a GitHub client using the supplied user credentials" do
    actor = Factories.user(github_token: "ghp_actor")
    client = described_class.client_for(repository: repository, user: actor)

    expect(client).to be_a(GithubClient)
    expect(client).to have_attributes(auth_source: :pat, access_token: actor.github_token)
  end
end
