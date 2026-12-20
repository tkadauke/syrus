require "rails_helper"

RSpec.describe RepositoryInfo do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(
      user: user,
      owner: "acme",
      name: "widgets",
      default_branch: "trunk",
      github_repository_id: 123
    )
  end
  let(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let(:client) { instance_double(GithubClient) }

  before do
    ChatWorkspace.rm_rf!(ChatWorkspace.path_for(chat_session))
    allow(client).to receive(:repository_info).with("acme/widgets").and_return(canonical_slug: "acme/widgets", default_branch: "trunk")
    allow(client).to receive(:repository_commits).and_return([ { sha: "abc", subject: "First" } ])
    allow(client).to receive(:repository_branches).and_return([ { name: "trunk", sha: "abc" } ])
  end

  after do
    ChatWorkspace.rm_rf!(ChatWorkspace.path_for(chat_session)) if chat_session.persisted?
  end

  it "returns ordinary and empty repositories with field provenance" do
    result = described_class.call(repository: repository, chat_session: chat_session, client: client)

    expect(result.recent_commits).to eq([ { sha: "abc", subject: "First" } ])
    expect(result.provenance).to include(recent_commits: "github", branches: "github")
    expect(result.incomplete_fields).to be_empty

    allow(client).to receive(:repository_commits).and_return([])
    allow(client).to receive(:repository_branches).and_return([])
    empty = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(empty.recent_commits).to eq([])
    expect(empty.branches).to eq([])
  end

  it "detects renamed or transferred repositories by immutable GitHub id" do
    allow(client).to receive(:repository_info).with("acme/widgets").and_raise(Octokit::NotFound)
    allow(client).to receive(:repository_info).with(123).and_return(canonical_slug: "other/widgets", default_branch: "main")

    result = described_class.call(repository: repository, chat_session: chat_session, client: client)

    expect(result.canonical_slug).to eq("other/widgets")
    expect(result.incomplete_fields).to include(include(field: "remote_repository", code: "repository_renamed_or_transferred"))
    expect(client).to have_received(:repository_commits).with("other/widgets", default_branch: "trunk")
  end

  it "classifies the immutable-id lookup failure instead of the original slug 404" do
    allow(client).to receive(:repository_info).with("acme/widgets").and_raise(Octokit::NotFound)

    {
      Octokit::TooManyRequests.new => "rate_limited",
      Octokit::Forbidden.new => "permission_denied",
      Octokit::Unauthorized.new => "permission_denied",
      Octokit::InternalServerError.new => "github_transient_failure"
    }.each do |fallback_error, expected_code|
      allow(client).to receive(:repository_info).with(123).and_raise(fallback_error)

      result = described_class.call(repository: repository, chat_session: chat_session, client: client)

      remote_error = result.incomplete_fields.find { |entry| entry[:field] == "remote_repository" }
      expect(remote_error).to include(code: expected_code)
      expect(remote_error[:message]).not_to include("Octokit", "api.github.com")
    end
  end

  it "distinguishes a configured default-branch mismatch" do
    allow(client).to receive(:repository_info).with("acme/widgets").and_return(canonical_slug: "acme/widgets", default_branch: "main")

    result = described_class.call(repository: repository, chat_session: chat_session, client: client)

    expect(result.remote_default_branch).to eq("main")
    expect(result.provenance[:default_branch]).to eq("attached_repository")
    expect(result.incomplete_fields).to include(include(field: "default_branch", code: "default_branch_mismatch"))
  end

  it "classifies installation, permission, rate-limit, transient, and missing failures without provider details" do
    installation = Factories.installation(user: user, repository_selection: "selected", selected_repository_ids: [])
    repository.update!(installation: installation)
    failures = {
      Octokit::NotFound.new => "installation_missing",
      Octokit::Forbidden.new => "permission_denied",
      Octokit::TooManyRequests.new => "rate_limited",
      Octokit::InternalServerError.new => "github_transient_failure"
    }

    failures.each do |error, code|
      allow(client).to receive(:repository_info).with("acme/widgets").and_raise(error)
      allow(client).to receive(:repository_info).with(123).and_raise(error)
      allow(client).to receive(:repository_commits).and_raise(error)
      allow(client).to receive(:repository_branches).and_raise(error)

      result = described_class.call(repository: repository, chat_session: chat_session, client: client)
      expect(result.incomplete_fields.map { |entry| entry[:code] }).to include(code)
      expect(result.incomplete_fields.to_s).not_to include("api.github.com", "Octokit")
    end

    repository.update!(installation: nil)
    allow(GithubClient).to receive(:active_installation_for).and_return(nil)
    allow(client).to receive(:repository_info).with("acme/widgets").and_raise(Octokit::NotFound)
    allow(client).to receive(:repository_info).with(123).and_raise(Octokit::NotFound)
    allow(client).to receive(:repository_commits).and_raise(Octokit::NotFound)
    allow(client).to receive(:repository_branches).and_raise(Octokit::NotFound)
    result = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(result.incomplete_fields).to include(include(code: "repository_missing"))
    expect(result.provenance).to include(recent_commits: "unavailable", branches: "unavailable")
  end

  it "classifies empty-repository and generic GitHub failures" do
    {
      Octokit::Conflict.new => "empty_repository",
      Octokit::Error.new => "github_failure"
    }.each do |error, expected_code|
      allow(client).to receive(:repository_info).with("acme/widgets").and_raise(error)
      allow(client).to receive(:repository_commits).and_raise(error)
      allow(client).to receive(:repository_branches).and_raise(error)

      result = described_class.call(repository: repository, chat_session: chat_session, client: client)

      expect(result.incomplete_fields.map { |entry| entry[:code] }).to include(expected_code)
      expect(result.incomplete_fields.to_s).not_to include("Octokit", "api.github.com")
    end
  end

  it "uses a local attached checkout for private remote data and recovers on a repeated call" do
    checkout = ChatWorkspace.repo_path_for(chat_session, repository)
    FileUtils.mkdir_p(checkout)
    system("git", "init", "-q", checkout.to_s, exception: true)
    system("git", "-C", checkout.to_s, "config", "user.email", "test@example.test", exception: true)
    system("git", "-C", checkout.to_s, "config", "user.name", "Test", exception: true)
    File.write(checkout.join("README.md"), "hello")
    system("git", "-C", checkout.to_s, "add", "README.md", exception: true)
    system("git", "-C", checkout.to_s, "commit", "-qm", "Local snapshot", exception: true)
    sha = `git -C #{Shellwords.escape(checkout.to_s)} rev-parse HEAD`.strip
    system("git", "-C", checkout.to_s, "update-ref", "refs/remotes/origin/trunk", sha, exception: true)

    allow(client).to receive(:repository_info).with("acme/widgets").and_raise(Octokit::NotFound)
    allow(client).to receive(:repository_info).with(123).and_raise(Octokit::NotFound)
    allow(client).to receive(:repository_commits).and_raise(Octokit::NotFound)
    allow(client).to receive(:repository_branches).and_raise(Octokit::NotFound)

    partial = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(partial.recent_commits).to include(include(sha: sha, subject: "Local snapshot"))
    expect(partial.provenance).to include(recent_commits: "local_checkout", branches: "local_checkout")
    expect(partial.incomplete_fields).to include(include(code: "permission_denied"))

    allow(client).to receive(:repository_info).with("acme/widgets").and_return(canonical_slug: "acme/widgets", default_branch: "trunk")
    allow(client).to receive(:repository_commits).and_return([ { sha: "remote", subject: "Recovered" } ])
    allow(client).to receive(:repository_branches).and_return([ { name: "trunk", sha: "remote" } ])
    recovered = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(recovered.provenance).to include(recent_commits: "github", branches: "github")
    expect(recovered.incomplete_fields).to be_empty
  end
end
