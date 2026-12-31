require "rails_helper"

RSpec.describe GitMirror::ContentProvider do
  let(:endpoint) { "http://git-mirror:8080" }
  let_it_be(:repository) { Factories.repository }
  let(:base) { "#{endpoint}/v1/repositories/#{repository.id}" }
  let(:sha) { "a" * 40 }
  let(:token) { GitMirror::Configuration.token }
  let(:provider) { described_class.build(repository: repository, user: repository.user) }

  # An upstream that can hand the mirror credentials, as a hosting plugin would.
  let(:upstream) do
    Class.new do
      include Syrus::Plugin::RepositoryContentProvider

      def self.provider_key = "host"
      def self.display_name = "Host"
      def self.role = :upstream
      def self.available_for?(_repository) = true
      def self.upstream_source(**) = nil
    end
  end

  before do
    allow(PluginRuntime::Services).to receive(:endpoint_for).and_call_original
    allow(PluginRuntime::Services).to receive(:endpoint_for).with("git-mirror").and_return(endpoint)
    allow(RepositoryContent).to receive(:upstream_source_for).and_call_original
    RepositoryContent.provider_classes_override = [ described_class, upstream ]
  end

  def stub_mirror(path, query, status: 200, body: "{}", headers: { "Content-Type" => "application/json" })
    stub_request(:get, "#{base}/#{path}").with(query: query, headers: { "Authorization" => "Bearer #{token}" })
      .to_return(status: status, body: body, headers: headers)
  end

  def stub_mirror_post(path, request_body, body: "{}")
    stub_request(:post, "#{base}/#{path}").with(body: request_body.to_json, headers: { "Authorization" => "Bearer #{token}" })
      .to_return(status: 200, body: body, headers: { "Content-Type" => "application/json" })
  end

  def error(code) = { error: { code: code, message: code } }.to_json

  describe ".available_for?" do
    it "serves git repositories while the service is up and an upstream can feed it" do
      expect(described_class.available_for?(repository)).to be(true)
    end

    it "steps aside when the service is not available" do
      allow(PluginRuntime::Services).to receive(:endpoint_for).and_call_original
      allow(PluginRuntime::Services).to receive(:endpoint_for).with("git-mirror").and_return(nil)

      expect(described_class.available_for?(repository)).to be(false)
      expect(described_class.build(repository: repository, user: repository.user)).to be_nil
    end

    it "steps aside when no upstream could keep it in sync" do
      RepositoryContent.provider_classes_override = [ described_class ]

      expect(described_class.available_for?(repository)).to be(false)
    end
  end

  it "resolves a ref, passing max_age through" do
    stub_mirror("resolve", { ref: "main", max_age: "0" }, body: { id: sha, observed_at: "2026-09-21T12:00:00Z" }.to_json)

    expect(provider.resolve("main", max_age: 0)).to have_attributes(id: sha, ref: "main", observed_at: Time.zone.parse("2026-09-21T12:00:00Z"))
  end

  it "lists a tree" do
    stub_mirror("tree", { revision: sha }, body: { entries: [
      { path: ".syrus.yml", type: "file", size: 9, content_id: "b1" },
      { path: "vendor/dep", type: "submodule", content_id: "c1" }
    ] }.to_json)

    expect(provider.tree(sha).map { |entry| [ entry.path, entry.type, entry.content_id ] })
      .to eq([ [ ".syrus.yml", "file", "b1" ], [ "vendor/dep", "submodule", "c1" ] ])
  end

  it "lists direct directory children" do
    stub_mirror("children", { revision: sha, path: "app" }, body: { entries: [
      { path: "app/models", type: "directory", content_id: "t1" },
      { path: "app/application.rb", type: "file", size: 9, content_id: "b1" }
    ] }.to_json)

    expect(provider.children(sha, "app").map { |entry| [ entry.path, entry.type ] })
      .to eq([ [ "app/models", "directory" ], [ "app/application.rb", "file" ] ])
  end

  it "reads raw bytes" do
    stub_mirror("blob", { revision: sha, path: "logo.png" }, body: "\x89PNG".b, headers: { "X-Content-Id" => "b2" })

    expect(provider.read(sha, "logo.png")).to have_attributes(bytes: "\x89PNG".b, content_id: "b2", size: 4)
  end

  it "reads workspace files and history through one mirror request" do
    request_body = { revision: sha, paths: %w[a.md large.md], max_bytes: 20, last_modified: true, history_limit: 25 }
    stub_mirror_post("workspace-files", request_body, body: {
      blobs: {
        "a.md" => { bytes: Base64.strict_encode64("hello"), size: 5, truncated: false, content_id: "blob" },
        "large.md" => { bytes: nil, size: 25, truncated: true, content_id: "large-blob" }
      },
      last_modified: { "a.md" => "2026-01-02T03:04:05Z" }, history_incomplete: false
    }.to_json)

    result = provider.workspace_files(sha, paths: %w[a.md large.md], max_bytes: 20, last_modified: true, history_limit: 25)

    expect(result[:blobs]["a.md"]).to have_attributes(text: "hello", content_id: "blob")
    expect(result[:blobs]["large.md"]).to have_attributes(bytes: "".b, size: 25, truncated: true, content_id: "large-blob")
    expect(result[:last_modified]["a.md"]).to eq(Time.zone.parse("2026-01-02T03:04:05Z"))
  end

  it "lists changes with line counts, and patches when asked" do
    stub_mirror("changes", { base: "b" * 40, head: sha }, body: { changes: [ { path: "new.rb", status: "renamed", previous_path: "old.rb", additions: 0, deletions: 0 } ] }.to_json)
    stub_mirror("changes", { base: "b" * 40, head: sha, patch: "1" }, body: { changes: [ { path: "a.rb", status: "modified", additions: 2, deletions: 1, patch_status: "oversized", patch_bytes: 300_000 } ] }.to_json)

    expect(provider.changes("b" * 40, sha).map(&:to_h)).to include(include(path: "new.rb", status: "renamed", previous_path: "old.rb", additions: 0))
    expect(provider.changes("b" * 40, sha, patch: true).sole).to have_attributes(additions: 2, deletions: 1, patch: nil, patch_status: "oversized", patch_bytes: 300_000)
  end

  it "fetches one exact-revision file patch" do
    stub_mirror("patch", { base: "b" * 40, head: sha, path: "app/a.rb" }, body: "@@ -1 +1 @@\n-old\n+new\n", headers: { "Content-Type" => "text/x-diff" })
    expect(provider.file_patch("b" * 40, sha, "app/a.rb")).to include("+new")
  end

  it "fetches a rename patch with valid UTF-8 text" do
    body = "@@ -1 +1 @@\n-café\n+Kaffee\n".dup.force_encoding(Encoding::BINARY)
    stub_mirror("patch", { base: "b" * 40, head: sha, path: "new.rb", previous_path: "old.rb" }, body: body, headers: { "Content-Type" => "text/x-diff" })

    patch = provider.file_patch("b" * 40, sha, "new.rb", previous_path: "old.rb")
    expect(patch).to include("café", "Kaffee")
    expect(patch.encoding).to eq(Encoding::UTF_8)
    expect(patch).to be_valid_encoding
  end

  it "streams a raw patch into the caller's IO" do
    stub_mirror("patch", { base: "b" * 40, head: sha, path: "large.rb" }, body: "chunked patch", headers: { "Content-Type" => "text/x-diff" })
    io = StringIO.new

    provider.file_patch_to(io, "b" * 40, sha, "large.rb")

    expect(io.string).to eq("chunked patch")
  end

  it "lists matching refs and compares revision ancestry" do
    stub_mirror("refs", { pattern: "deploy-*", max_age: "0" }, body: { refs: [ { name: "deploy-2", revision_id: sha, observed_at: "2026-09-22T12:00:00Z" } ] }.to_json)
    stub_mirror("relation", { base: "b" * 40, head: sha }, body: { relation: "ahead" }.to_json)

    expect(provider.refs(pattern: "deploy-*", max_age: 0).sole).to have_attributes(name: "deploy-2", revision_id: sha)
    expect(provider.relation("b" * 40, sha)).to eq(:ahead)
  end

  it "lists commit history and the merge base, with no cap on how many commits come back" do
    stub_mirror("history", { base: "b" * 40, head: sha }, body: {
      commits: [ { "sha" => sha, "message" => "Implement feature", "authored_at" => "2026-09-22T12:00:00Z" } ],
      merge_base_id: "b" * 40
    }.to_json)

    result = provider.history("b" * 40, sha)

    expect(result.merge_base_id).to eq("b" * 40)
    expect(result.commits.sole).to have_attributes(sha: sha, message: "Implement feature", authored_at: Time.zone.parse("2026-09-22T12:00:00Z"))
  end

  it "reads a commit's tree SHA" do
    stub_mirror("tree_sha", { revision: sha }, body: { tree_sha: "t" * 40 }.to_json)

    expect(provider.tree_sha(sha)).to eq("t" * 40)
  end

  it "reports numeric ahead/behind divergence" do
    stub_mirror("divergence", { base: "b" * 40, head: sha }, body: { ahead: 3, behind: 1 }.to_json)

    expect(provider.divergence("b" * 40, sha)).to eq(RepositoryContent::Divergence.new(ahead: 3, behind: 1))
  end

  describe "errors" do
    it "treats a missing file in a known commit as final" do
      stub_mirror("blob", { revision: sha, path: "gone" }, status: 404, body: error("not_found"))

      expect { provider.read(sha, "gone") }.to raise_error(RepositoryContent::NotFound)
    end

    it "lets the host answer for commits, repositories, and operations the mirror does not have" do
      stub_mirror("blob", { revision: sha, path: "a" }, status: 404, body: error("unknown_revision"))
      stub_mirror("tree", { revision: sha }, status: 404, body: error("unknown_repository"))
      stub_mirror("changes", { base: sha, head: sha }, status: 501, body: error("unsupported"))  # e.g. no merge base
      stub_mirror("resolve", { ref: "main", max_age: "60" }, status: 503, body: error("unavailable"))
      stub_mirror("history", { base: sha, head: sha }, status: 501, body: error("unsupported"))

      expect { provider.read(sha, "a") }.to raise_error(RepositoryContent::UnknownRevision)
      expect { provider.tree(sha) }.to raise_error(RepositoryContent::Unavailable)
      expect { provider.changes(sha, sha) }.to raise_error(RepositoryContent::Unsupported)
      expect { provider.resolve("main", max_age: 60) }.to raise_error(RepositoryContent::Unavailable)
      expect { provider.history(sha, sha) }.to raise_error(RepositoryContent::Unsupported)
    end

    it "treats an unreachable service as unavailable" do
      stub_request(:get, "#{base}/tree").with(query: { revision: sha }).to_raise(Errno::ECONNREFUSED)

      expect { provider.tree(sha) }.to raise_error(RepositoryContent::Unavailable)
    end
  end

  describe "after the mirror restarts" do
    let(:source) { RepositoryContent::Source.new(vcs: "git", url: "https://example.test/r.git", password: "short-lived") }

    # It serves from disk but has no credential until the next sync tick;
    # the first read re-registers the repository instead of waiting.
    it "registers the repository on the spot and asks again" do
      allow(RepositoryContent).to receive(:upstream_source_for).with(repository).and_return(source)
      register = stub_request(:put, base).to_return(status: 200, body: "{}")
      stub_mirror("resolve", { ref: "main", max_age: "60" }, status: 503, body: error("unregistered"))
        .then.to_return(status: 200, body: { id: sha, observed_at: "2026-09-22T02:30:00Z" }.to_json)

      expect(provider.resolve("main", max_age: 60).id).to eq(sha)
      expect(register).to have_been_requested.once
    end

    it "falls through to the host when there is nothing to register with" do
      allow(RepositoryContent).to receive(:upstream_source_for).and_return(nil)
      stub_mirror("tree", { revision: sha }, status: 503, body: error("unregistered"))

      expect { provider.tree(sha) }.to raise_error(RepositoryContent::Unavailable)
    end

    it "attempts reactive registration only once when the mirror stays unregistered" do
      allow(RepositoryContent).to receive(:upstream_source_for).with(repository).and_return(source)
      register = stub_request(:put, base).to_return(status: 200, body: "{}")
      stub_mirror("tree", { revision: sha }, status: 503, body: error("unregistered"))

      2.times do
        expect { provider.tree(sha) }.to raise_error(RepositoryContent::Unavailable)
      end

      expect(RepositoryContent).to have_received(:upstream_source_for).with(repository).once
      expect(register).to have_been_requested.once
    end
  end

  # Replicas first: with the mirror answering, the host is never asked; when
  # the mirror cannot answer, the host is.
  it "sits in front of the upstream in the content chain" do
    host_reads = []
    reads = host_reads
    upstream.define_singleton_method(:build) { |**| Object.new.tap { |o| o.define_singleton_method(:read) { |_id, path| reads << path; RepositoryContent::Blob.new(path: path, bytes: "from host") } } }
    stub_mirror("blob", { revision: sha, path: "a" }, body: "from mirror")
    stub_mirror("blob", { revision: sha, path: "b" }, status: 404, body: error("unknown_revision"))
    content = RepositoryContent.for(repository)

    expect(content.read(content.revision(sha), "a").text).to eq("from mirror")
    expect(content.read(content.revision(sha), "b").text).to eq("from host")
    expect(host_reads).to eq([ "b" ])
  end
end
