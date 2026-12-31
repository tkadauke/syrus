require "rails_helper"

RSpec.describe RepoDeploymentStagesReader do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main") }
  let(:stages_yml) do
    <<~YAML
      deployment_stages:
        - name: staging
          label: Staging
          tag: staging
    YAML
  end

  before do
    described_class.clear_cache!
  end

  after do
    described_class.clear_cache!
  end

  it "returns a disabled plan when .syrus.yml cannot be read" do
    stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("rate limited"))

    result = described_class.new(repository: repository, user: user).resolve

    expect(result).not_to be_enabled
    expect(result.note).to eq("rate limited")
  end

  it "returns a disabled plan when the repository has no .syrus.yml" do
    stub_repository_content(repository, files: {})

    expect(described_class.new(repository: repository, user: user).resolve.note).to eq("no .syrus.yml")
  end

  it "returns deployment stages from .syrus.yml" do
    stub_repository_content(repository, files: { ".syrus.yml" => stages_yml })

    result = described_class.new(repository: repository, user: user).resolve

    expect(result).to be_enabled
    expect(result.stages.first.name).to eq("staging")
  end

  it "caches repository lookups within the process TTL" do
    stub_repository_content(repository, files: { ".syrus.yml" => stages_yml })

    first = described_class.for_repository(repository)
    stub_repository_content(repository, files: {})
    second = described_class.for_repository(repository)

    expect(first).to be_enabled
    expect(second.stages.first.name).to eq("staging")
    travel RepoDeploymentStagesReader::CACHE_TTL + 1.second do
      expect(described_class.for_repository(repository)).not_to be_enabled
    end
  end

  it "can bypass the process cache" do
    stub_repository_content(repository, files: { ".syrus.yml" => stages_yml })

    expect(described_class.for_repository(repository, cached: false)).to be_enabled
    stub_repository_content(repository, files: {})
    expect(described_class.for_repository(repository, cached: false)).not_to be_enabled
  end
end
