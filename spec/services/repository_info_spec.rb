require "rails_helper"

RSpec.describe RepositoryInfo do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) do
    Factories.repository(
      user: user,
      owner: "acme",
      name: "widgets",
      default_branch: "trunk",
      github_repository_id: 123
    )
  end
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository) }
  let(:client) { GithubClient.new(user) }
  let(:repo_path) { "repos/acme/widgets" }

  def github_get(path, body, status: 200, query: nil)
    if status == :rate_limited
      status = 403
      body = { message: "API rate limit exceeded" }
    end
    request = stub_request(:get, "https://api.github.com/#{path}")
    request.with(query: hash_including(query)) if query
    request.to_return(status: status, body: body.to_json, headers: { "Content-Type" => "application/json" })
  end

  def stub_snapshot(slug: "acme/widgets", sha: "abc", subject: "First", status: 200)
    commits = sha ? [ { sha: sha, commit: { message: subject } } ] : []
    branches = sha ? [ { name: "trunk", commit: { sha: sha } } ] : []
    github_get("repos/#{slug}/commits", commits, status: status, query: { sha: "trunk" })
    github_get("repos/#{slug}/branches", branches, status: status, query: {})
  end

  def stub_failure(status)
    github_get(repo_path, {}, status: status)
    github_get("repositories/123", {}, status: status)
    stub_snapshot(status: status)
  end

  before do
    ChatWorkspace.rm_rf!(ChatWorkspace.path_for(chat_session))
    github_get(repo_path, { full_name: "acme/widgets", default_branch: "trunk" })
    stub_snapshot
  end

  after do
    ChatWorkspace.rm_rf!(ChatWorkspace.path_for(chat_session)) if chat_session.persisted?
  end

  it "returns ordinary and empty repositories with field provenance" do
    result = described_class.call(repository: repository, chat_session: chat_session, client: client)

    expect(result.recent_commits).to eq([ { sha: "abc", subject: "First" } ])
    expect(result.provenance).to include(recent_commits: "github", branches: "github")
    expect(result.incomplete_fields).to be_empty

    stub_snapshot(sha: nil)
    empty = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(empty.recent_commits).to eq([])
    expect(empty.branches).to eq([])
  end

  it "detects renamed or transferred repositories by immutable GitHub id" do
    github_get(repo_path, {}, status: 404)
    github_get("repositories/123", { full_name: "other/widgets", default_branch: "main" })
    stub_snapshot(slug: "other/widgets", sha: "renamed")

    result = described_class.call(repository: repository, chat_session: chat_session, client: client)

    expect(result.canonical_slug).to eq("other/widgets")
    expect(result.incomplete_fields).to include(include(field: "remote_repository", code: "repository_renamed_or_transferred"))
    expect(result.recent_commits).to include(include(sha: "renamed"))
  end

  it "classifies the immutable-id lookup failure instead of the original slug 404" do
    github_get(repo_path, {}, status: 404)

    {
      :rate_limited => "rate_limited",
      403 => "permission_denied",
      401 => "permission_denied",
      500 => "github_transient_failure"
    }.each do |status, expected_code|
      github_get("repositories/123", {}, status: status)

      result = described_class.call(repository: repository, chat_session: chat_session, client: client)

      remote_error = result.incomplete_fields.find { |entry| entry[:field] == "remote_repository" }
      expect(remote_error).to include(code: expected_code)
      expect(remote_error[:message]).not_to include("Octokit", "api.github.com")
    end
  end

  it "distinguishes a configured default-branch mismatch" do
    github_get(repo_path, { full_name: "acme/widgets", default_branch: "main" })

    result = described_class.call(repository: repository, chat_session: chat_session, client: client)

    expect(result.remote_default_branch).to eq("main")
    expect(result.provenance[:default_branch]).to eq("attached_repository")
    expect(result.incomplete_fields).to include(include(field: "default_branch", code: "default_branch_mismatch"))
  end

  it "classifies installation, permission, rate-limit, transient, and missing failures without provider details" do
    installation = Factories.installation(user: user, repository_selection: "selected", selected_repository_ids: [])
    repository.update!(installation: installation)
    failures = {
      404 => "installation_missing",
      403 => "permission_denied",
      :rate_limited => "rate_limited",
      500 => "github_transient_failure"
    }

    failures.each do |status, code|
      stub_failure(status)

      result = described_class.call(repository: repository, chat_session: chat_session, client: client)
      expect(result.incomplete_fields.map { |entry| entry[:code] }).to include(code)
      expect(result.incomplete_fields.to_s).not_to include("api.github.com", "Octokit")
    end

    repository.update!(installation: nil)
    installation.destroy!
    stub_failure(404)
    result = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(result.incomplete_fields).to include(include(code: "repository_missing"))
    expect(result.provenance).to include(recent_commits: "unavailable", branches: "unavailable")
  end

  it "classifies empty-repository and generic GitHub failures" do
    {
      409 => "empty_repository",
      400 => "github_failure"
    }.each do |status, expected_code|
      stub_failure(status)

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

    stub_failure(404)

    partial = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(partial.recent_commits).to include(include(sha: sha, subject: "Local snapshot"))
    expect(partial.provenance).to include(recent_commits: "local_checkout", branches: "local_checkout")
    expect(partial.incomplete_fields).to include(include(code: "permission_denied"))

    github_get(repo_path, { full_name: "acme/widgets", default_branch: "trunk" })
    stub_snapshot(sha: "remote", subject: "Recovered")
    recovered = described_class.call(repository: repository, chat_session: chat_session, client: client)
    expect(recovered.provenance).to include(recent_commits: "github", branches: "github")
    expect(recovered.incomplete_fields).to be_empty
  end
end
