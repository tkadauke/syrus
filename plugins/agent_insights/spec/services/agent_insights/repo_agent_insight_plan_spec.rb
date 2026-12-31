require "rails_helper"

RSpec.describe AgentInsights::RepoPlan do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }

  it "defaults to no prepare when .syrus.yml cannot be read" do
    failure = RepositoryContent::Unavailable.new("rate limited")
    stub_repository_content_failure(repository, failure)
    job = Factories.job_record(repository: repository)

    result = described_class.for_job(job)

    expect(result).not_to be_prepare
    expect(result.note).to eq(failure.message)
  end

  it "returns no prepare when .syrus.yml is absent" do
    stub_repository_content(repository, files: {})

    result = described_class.new(repository: repository, user: user).resolve

    expect(result).not_to be_prepare
    expect(result.source).to eq("none")
    expect(result.note).to be_present
  end

  it "honors agent_insight.prepare opt-in" do
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      prepare:
        - bundle install
      agent_insight:
        prepare: true
    YAML

    result = described_class.new(repository: repository, user: user).resolve

    expect(result).to be_prepare
    expect(result.source).to eq(".syrus.yml")
  end

  it "does not infer prepare from the normal prepare list" do
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      prepare:
        - bundle install
    YAML

    result = described_class.new(repository: repository, user: user).resolve

    expect(result).not_to be_prepare
    expect(result.source).to eq(".syrus.yml")
    expect(result.note).to be_present
  end
end
