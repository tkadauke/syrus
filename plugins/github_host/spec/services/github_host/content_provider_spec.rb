require "rails_helper"

RSpec.describe GithubHost::ContentProvider do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:client) { GithubClient.new(user:, repository:) }
  let(:provider) { described_class.new(repository: repository, user: user, client: client) }
  let(:sha) { "a" * 40 }

  def rate_limited = Octokit::TooManyRequests.new

  # These specs exercise the real provider, not the suite's default fake.
  before { RepositoryContent.provider_classes_override = nil }

  describe ".build" do
    it "needs GitHub credentials" do
      expect(described_class.build(repository: repository, user: user)).to be_a(described_class)
      tokenless = Factories.user
      bare_repository = Factories.repository(user: tokenless)
      expect(described_class.build(repository: bare_repository, user: tokenless)).to be_nil
    end
  end

  describe ".upstream_source" do
    it "hands out the clone URL with the owner's PAT, which does not expire" do
      source = described_class.upstream_source(repository: repository, user: user)

      expect(source).to have_attributes(vcs: "git", url: "https://github.com/acme/widgets.git",
                                        username: "x-access-token", password: "ghp_test_token", expires_at: nil)
      expect(source.inspect).not_to include("ghp_test_token")
    end

    it "prefers the App installation token and says when it expires" do
      expires_at = 50.minutes.from_now.change(nsec: 0)
      installation = Factories.installation(user:, cached_token: "ghs_installation", cached_token_expires_at: expires_at)
      allow(GithubClient).to receive(:active_installation_for).and_call_original
      allow(GithubClient).to receive(:active_installation_for).with(repository: repository, user: user).and_return(installation)

      expect(described_class.upstream_source(repository: repository, user: user))
        .to have_attributes(password: "ghs_installation", expires_at: expires_at)
    end

    it "has nothing to offer without credentials" do
      tokenless = Factories.user

      expect(described_class.upstream_source(repository: Factories.repository(user: tokenless), user: tokenless)).to be_nil
    end
  end

  it "registers as an upstream for git repositories" do
    expect(described_class.role).to eq(:upstream)
    expect(described_class.available_for?(repository)).to be(true)
    expect(Syrus::PluginRegistry.providers_for(:repository_content_provider)).to include(described_class)
  end

  describe "#resolve" do
    it "takes a commit SHA as already resolved, without asking GitHub" do
      expect(provider.resolve(sha.upcase, max_age: 0)).to have_attributes(id: sha)
    end

    it "resolves a branch to its commit" do
      allow(client).to receive(:commit_sha_for).with("acme/widgets", "main").and_return(sha)

      expect(provider.resolve("main", max_age: 60)).to have_attributes(id: sha, ref: "main")
    end

    it "reports an unknown ref as UnknownRevision and a rate limit as Unavailable" do
      allow(client).to receive(:commit_sha_for).with("acme/widgets", "gone").and_raise(Octokit::NotFound)
      allow(client).to receive(:commit_sha_for).with("acme/widgets", "main").and_raise(rate_limited)

      expect { provider.resolve("gone", max_age: 60) }.to raise_error(RepositoryContent::UnknownRevision)
      expect { provider.resolve("main", max_age: 60) }.to raise_error(RepositoryContent::Unavailable)
    end
  end

  describe "#tree" do
    it "maps files, symlinks, and submodules, and leaves directories out" do
      allow(client).to receive(:commit_tree_entries).with("acme/widgets", sha).and_return(
        truncated: false,
        entries: [
          { path: "lib", type: "tree", mode: "040000", size: nil, sha: "t" },
          { path: "lib/a.rb", type: "blob", mode: "100644", size: 12, sha: "b1" },
          { path: "current", type: "blob", mode: "120000", size: 5, sha: "b2" },
          { path: "vendor/dep", type: "commit", mode: "160000", size: nil, sha: "c1" }
        ]
      )

      expect(provider.tree(sha).map { |entry| [ entry.path, entry.type, entry.content_id ] }).to eq([
        [ "lib/a.rb", "file", "b1" ],
        [ "current", "symlink", "b2" ],
        [ "vendor/dep", "submodule", "c1" ]
      ])
    end

    it "refuses to pass off a truncated tree as complete, but hands over what it got" do
      allow(client).to receive(:commit_tree_entries)
        .and_return(truncated: true, entries: [ { path: "a.rb", type: "blob", mode: "100644", size: 1, sha: "b" } ])

      expect { provider.tree(sha) }.to raise_error(RepositoryContent::Truncated) { |error| expect(error.partial.map(&:path)).to eq([ "a.rb" ]) }
    end
  end

  describe "#children" do
    it "returns direct files and directories" do
      allow(client).to receive(:commit_tree_children).with("acme/widgets", sha, "lib").and_return(
        truncated: false,
        entries: [
          { path: "lib/tasks", type: "tree", mode: "040000", size: nil, sha: "t1" },
          { path: "lib/a.rb", type: "blob", mode: "100644", size: 12, sha: "b1" }
        ]
      )

      expect(provider.children(sha, "lib").map { |entry| [ entry.path, entry.type ] }).to eq([
        [ "lib/tasks", "directory" ],
        [ "lib/a.rb", "file" ]
      ])
    end
  end

  describe "#read" do
    it "returns the file's bytes addressed by its blob SHA" do
      allow(client).to receive(:file_bytes_at).with("acme/widgets", ".syrus.yml", sha).and_return(bytes: "grade: []", size: 9, sha: "blob")

      expect(provider.read(sha, ".syrus.yml")).to have_attributes(text: "grade: []", size: 9, content_id: "blob")
    end

    it "separates a missing file (NotFound) from an unknown revision and an outage" do
      allow(client).to receive(:file_bytes_at).with("acme/widgets", "missing", sha).and_return(nil)
      allow(client).to receive(:file_bytes_at).with("acme/widgets", "a", "gone").and_raise(Octokit::NotFound)
      allow(client).to receive(:file_bytes_at).with("acme/widgets", "a", sha).and_raise(Octokit::BadGateway)

      expect { provider.read(sha, "missing") }.to raise_error(RepositoryContent::NotFound)
      expect { provider.read("gone", "a") }.to raise_error(RepositoryContent::UnknownRevision)
      expect { provider.read(sha, "a") }.to raise_error(RepositoryContent::Unavailable)
    end

    it "treats failing to get a client at all as Unavailable" do
      unclientable = described_class.new(repository: repository, user: user)
      allow(GithubClient).to receive(:for).and_raise(Faraday::ConnectionFailed, "boom")

      expect { unclientable.read(sha, "a") }.to raise_error(RepositoryContent::Unavailable)
    end
  end

  it "reads workspace blobs and modification dates in one client operation" do
    expect(client).to receive(:workspace_files).once.with("acme/widgets", sha, %w[notes.md image.png], include_last_modified: true).and_return(
      "notes.md" => { blob: { text: "hello", byteSize: 5, isBinary: false, isTruncated: false, oid: "b1" }, authored_at: "2026-01-02T03:04:05Z" },
      "image.png" => { blob: { text: nil, byteSize: 12, isBinary: true, isTruncated: false, oid: "b2" }, authored_at: nil }
    )

    result = provider.workspace_files(sha, paths: %w[notes.md image.png], max_bytes: 10, last_modified: true, history_limit: 25)

    expect(result[:blobs]["notes.md"]).to have_attributes(text: "hello", size: 5)
    expect(result[:blobs]["image.png"].bytes).to include("\0")
    expect(result[:last_modified]["notes.md"]).to eq(Time.zone.parse("2026-01-02T03:04:05Z"))
  end

  describe "#changes" do
    it "maps GitHub statuses onto the contract's" do
      allow(client).to receive(:compare_file_changes).with("acme/widgets", "base", "head").and_return(
        truncated: false,
        files: [
          { path: "new.rb", previous_path: "old.rb", status: "renamed", additions: 0, deletions: 0, patch: nil },
          { path: "gone.rb", previous_path: nil, status: "removed", additions: 0, deletions: 3, patch: "-x" },
          { path: "copy.rb", previous_path: nil, status: "copied", additions: 3, deletions: 0, patch: "+x" }
        ]
      )

      result = provider.changes("base", "head", patch: false)

      expect(result.map { |change| [ change.path, change.status, change.previous_path, change.patch ] }).to eq([
        [ "new.rb", "renamed", "old.rb", nil ],
        [ "gone.rb", "deleted", nil, nil ],
        [ "copy.rb", "added", nil, nil ]
      ])
    end

    it "refuses to pass off GitHub's 300-file cap as the whole change, but hands over what it got" do
      allow(client).to receive(:compare_file_changes)
        .and_return(truncated: true, files: [ { path: "a.rb", status: "modified", additions: 1, deletions: 0, patch: "@@" } ])

      expect { provider.changes("base", "head", patch: true) }
        .to raise_error(RepositoryContent::Truncated) { |error| expect(error.partial.map(&:patch)).to eq([ "@@" ]) }
    end
  end

  it "lists matching tags and compares revision ancestry" do
    allow(client).to receive(:list_tags).with("acme/widgets", pattern: "deploy-*").and_return([ { name: "deploy-2", sha: sha } ])
    allow(client).to receive(:compare_commits).with("acme/widgets", "base", sha).and_return(status: "ahead")

    expect(provider.refs(pattern: "deploy-*", max_age: 0).sole).to have_attributes(name: "deploy-2", revision_id: sha)
    expect(provider.relation("base", sha)).to eq(:ahead)
  end

  describe "#history" do
    it "returns the commits since the merge base, plus the merge base itself" do
      allow(client).to receive(:compare_commits).with("acme/widgets", "base", sha).and_return(
        truncated: false,
        merge_base_sha: "base",
        commits: [
          { sha: sha, short_sha: sha[0, 7], message: "Implement feature", date: "2026-09-22T12:00:00Z" }
        ]
      )

      result = provider.history("base", sha)

      expect(result.merge_base_id).to eq("base")
      expect(result.commits.sole).to have_attributes(sha: sha, message: "Implement feature", authored_at: "2026-09-22T12:00:00Z")
    end

    it "refuses to pass off GitHub's 250-commit cap as the whole history, but hands over what it got" do
      allow(client).to receive(:compare_commits)
        .and_return(truncated: true, merge_base_sha: "base", commits: [ { sha: sha, message: "m", date: "2026-09-22T12:00:00Z" } ])

      expect { provider.history("base", sha) }
        .to raise_error(RepositoryContent::Truncated) { |error| expect(error.partial.commits.map(&:sha)).to eq([ sha ]) }
    end

    it "reports an unknown revision as UnknownRevision and a rate limit as Unavailable" do
      allow(client).to receive(:compare_commits).with("acme/widgets", "gone", sha).and_raise(Octokit::NotFound)
      allow(client).to receive(:compare_commits).with("acme/widgets", "base", sha).and_raise(rate_limited)

      expect { provider.history("gone", sha) }.to raise_error(RepositoryContent::UnknownRevision)
      expect { provider.history("base", sha) }.to raise_error(RepositoryContent::Unavailable)
    end
  end

  describe "#commits" do
    it "lists commits from one revision without requiring a merge base" do
      allow(client).to receive(:commits_for).with("acme/widgets", sha, limit: 50).and_return([
        { sha: sha, message: "Create coworker home", date: "2026-10-29T12:00:00Z" }
      ])

      expect(provider.commits(sha, limit: 50).sole)
        .to have_attributes(sha: sha, message: "Create coworker home", authored_at: "2026-10-29T12:00:00Z")
    end
  end

  describe "#tree_sha" do
    it "reads the commit's root tree SHA" do
      allow(client).to receive(:commit_tree_sha).with("acme/widgets", sha).and_return("t" * 40)

      expect(provider.tree_sha(sha)).to eq("t" * 40)
    end

    it "reports an unknown revision and a rate limit distinctly" do
      allow(client).to receive(:commit_tree_sha).with("acme/widgets", "gone").and_raise(Octokit::NotFound)
      allow(client).to receive(:commit_tree_sha).with("acme/widgets", sha).and_raise(rate_limited)

      expect { provider.tree_sha("gone") }.to raise_error(RepositoryContent::UnknownRevision)
      expect { provider.tree_sha(sha) }.to raise_error(RepositoryContent::Unavailable)
    end
  end

  describe "#divergence" do
    it "reports numeric ahead/behind divergence" do
      allow(client).to receive(:compare_divergence).with("acme/widgets", "base", sha).and_return(ahead: 3, behind: 1)

      expect(provider.divergence("base", sha)).to eq(RepositoryContent::Divergence.new(ahead: 3, behind: 1))
    end

    it "treats an unknown revision as UnknownRevision, not Unavailable" do
      allow(client).to receive(:compare_divergence).with("acme/widgets", "gone", sha).and_raise(Octokit::NotFound)

      expect { provider.divergence("gone", sha) }.to raise_error(RepositoryContent::UnknownRevision)
    end

    it "treats a GitHub outage as Unavailable" do
      allow(client).to receive(:compare_divergence).and_raise(Octokit::ServerError.new(status: 500))

      expect { provider.divergence("base", sha) }.to raise_error(RepositoryContent::Unavailable)
    end
  end

  it "answers through RepositoryContent end to end" do
    allow(GithubClient).to receive(:for).and_return(client)
    allow(client).to receive(:commit_sha_for).and_return(sha)
    allow(client).to receive(:file_bytes_at).with("acme/widgets", ".syrus.yml", sha).and_return(bytes: "grade: []", size: 9, sha: "blob")

    content = RepositoryContent.for(repository, user: user)

    expect(content.read(content.resolve("main"), ".syrus.yml").text).to eq("grade: []")
  end
end
