require "rails_helper"

RSpec.describe App::RepositoryFeatureRecommendations do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, ci_health: "unknown", grader_health: "unknown") }
  let(:snapshot) { {} }

  before do
    allow(App::PreviewAvailability).to receive(:configured?).and_return(false)
    stub_repository_content(repository, files: snapshot)
  end

  # `.syrus.yml` and the repo file tree are read through RepositoryContent
  # (see RepositoryFeatureRecommendations#syrus_yml / #repo_files), not from
  # the local bare clone — this service is called from the web tier, which
  # doesn't share the worker's on-disk clone.
  def recommendations
    described_class.new(repository: repository, user: user).recommendations
  end

  def stub_syrus_yml(content)
    snapshot[SyrusYml::CONFIG_FILE] = content
    stub_repository_content(repository, files: snapshot)
  end

  def stub_repo_files(paths)
    paths.each { |path| snapshot[path] ||= "" }
    stub_repository_content(repository, files: snapshot)
  end

  it "does not recommend visual review for browser apps without explicit visual review (on by default)" do
    stub_repo_files(%w[package.json src/App.tsx])
    stub_syrus_yml("preview:\n  start: npm run dev\n")

    ids = recommendations.map { |entry| entry.fetch(:id) }

    expect(ids).not_to include("visual_review")
  end

  it "recommends visual review for browser apps that explicitly disabled it" do
    stub_repo_files(%w[package.json src/App.tsx])
    stub_syrus_yml("preview:\n  start: npm run dev\nvisual_review:\n  enabled: false\n")

    expect(recommendations).to include(hash_including(
      id: "visual_review",
      cta: include(kind: "job", action_id: "visual_review")
    ))
  end

  it "does not recommend visual review when the repo explicitly enabled it" do
    # Regression: this must be resolved from the GitHub-fetched config, not
    # the repository's local bare clone (which the web tier can't see) — see
    # "Deploy target" in CLAUDE.md ("Web pods don't need this volume").
    stub_repo_files(%w[package.json])
    stub_syrus_yml("preview:\n  start: npm run dev\nvisual_review:\n  enabled: true\n")

    ids = recommendations.map { |entry| entry.fetch(:id) }

    expect(ids).not_to include("visual_review")
  end

  it "recommends one-click prepare enablement when prepare is disabled" do
    repository.update!(prepare_enabled: false)

    recommendation = recommendations.find { |entry| entry.fetch(:id) == "syrus_prepare" }

    expect(recommendation).to include(cta: include(kind: "toggle", action_id: "enable_prepare"))
  end

  it "recommends pinning prepare commands when the repository has no .syrus.yml" do
    expect(recommendations.map { |entry| entry.fetch(:id) }).to include("syrus_prepare")
  end

  # A rate limit is not evidence the repository lacks a config.
  it "does not recommend pinning prepare commands when .syrus.yml could not be read" do
    stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("rate limited"))

    expect(recommendations.map { |entry| entry.fetch(:id) }).not_to include("syrus_prepare")
  end

  it "does not recommend pinning prepare commands when they are already configured" do
    stub_syrus_yml("prepare:\n  - bundle install\n")

    ids = recommendations.map { |entry| entry.fetch(:id) }

    expect(ids).not_to include("syrus_prepare")
  end

  it "recommends a server-owned CI setup job when CI is not configured and no workflow exists" do
    repository.update!(ci_health: "not_configured")
    stub_repo_files(%w[Gemfile])

    recommendation = recommendations.find { |entry| entry.fetch(:id) == "github_actions_ci" }

    expect(recommendation).to include(cta: include(kind: "job", action_id: "github_actions_ci"))
  end

  it "does not recommend GitHub Actions when a workflow already exists" do
    repository.update!(ci_health: "not_configured")
    stub_repo_files([".github/workflows/ci.yml"])

    ids = recommendations.map { |entry| entry.fetch(:id) }

    expect(ids).not_to include("github_actions_ci")
  end

  it "does not recommend delivery tracks when they are already configured" do
    repository.update!(default_branch: "release")
    stub_syrus_yml("delivery:\n  promotion:\n    enabled: true\n")

    ids = recommendations.map { |entry| entry.fetch(:id) }

    expect(ids).not_to include("delivery_tracks")
  end

  it "limits the banner stack to three ordered recommendations" do
    repository.update!(prepare_enabled: false, pr_cost_footer_enabled: false, ci_health: "not_configured")
    allow(App::PreviewAvailability).to receive(:configured?).and_return(true)
    stub_repo_files(%w[package.json])
    stub_syrus_yml("preview:\n  start: npm run dev\nvisual_review:\n  enabled: false\n")

    expect(recommendations.size).to eq(3)
    expect(recommendations.map { |entry| entry.fetch(:id) }).to eq(%w[visual_review preview_seed_data syrus_prepare])
  end

  it "resolves prompt templates for job actions without client-provided prompt text" do
    action = described_class.job_action("github_actions_ci")

    expect(action.fetch(:title)).to eq("Add GitHub Actions CI")
    expect(action.fetch(:prompt)).to include("CI")
  end

  describe "seed-ish preview failures" do
    let(:yml) { "preview:\n  start: npm run dev\nvisual_review:\n  seed_notes: log in as demo\n" }

    def preview_failure(phase:, message:)
      env = PreviewEnvironment.create!(repository: repository, state: "starting")
      env.update_columns(state: "failed", error_message: message, failed_phase: phase)
    end

    before do
      allow(App::PreviewAvailability).to receive(:configured?).and_return(true)
      stub_syrus_yml(yml)
    end

    it "recommends better seed data when the latest preview failed in a seed-ish phase" do
      preview_failure(phase: "seed", message: "preview seed command exited non-zero")

      expect(recommendations.map { |entry| entry.fetch(:id) }).to include("preview_seed_data")
    end

    it "does not decide from the error message: seed wording in a boot failure changes nothing" do
      preview_failure(phase: "boot", message: "no free preview port available (seed, setup, health, connect, login)")

      expect(recommendations.map { |entry| entry.fetch(:id) }).not_to include("preview_seed_data")
    end

    it "does not guess from the message of a failure recorded without a phase" do
      preview_failure(phase: nil, message: "seed command timed out")

      expect(recommendations.map { |entry| entry.fetch(:id) }).not_to include("preview_seed_data")
    end
  end
end
