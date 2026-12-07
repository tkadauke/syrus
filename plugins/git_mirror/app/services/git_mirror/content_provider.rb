module GitMirror
  # The mirror as a repository content replica: asked before the hosting
  # platform, and falling through to it whenever it cannot answer. See
  # Syrus::Host::RepositoryContentProvider for the contract.
  class ContentProvider
    include Syrus::Host::RepositoryContentProvider

    class << self
      def provider_key = "git_mirror"
      def display_name = "Git Mirror"
      def role = :replica

      # A mirror serves a repository only while the service is up and some
      # upstream can give it credentials to stay in sync. Both checks are
      # local: the service status is what Plugin Runtime last recorded.
      def available_for?(repository)
        repository.present? && repository.vcs == "git" && endpoint.present? && upstream_for?(repository)
      end

      def build(repository:, user:)
        url = endpoint
        url ? new(repository: repository, client: Client.new(endpoint: url)) : nil
      end

      def endpoint
        PluginRuntime::Services.endpoint_for(Configuration::SERVICE_NAME)
      end

      private

      def upstream_for?(repository)
        Syrus::Host::ContentReader.provider_classes.any? do |klass|
          klass != self && klass.role == :upstream && klass.respond_to?(:upstream_source) && klass.available_for?(repository)
        end
      end
    end

    def initialize(repository:, client:)
      @repository = repository
      @client = client
    end

    def resolve(ref, max_age:)
      result = registered { @client.resolve(mirror_id, ref, max_age: max_age) }
      Syrus::Host::ContentRevision.new(id: result.fetch("id"), ref: ref, observed_at: Time.zone.parse(result.fetch("observed_at")))
    end

    def tree(revision_id)
      registered { @client.tree(mirror_id, revision_id) }.map do |entry|
        Syrus::Host::ContentEntry.new(path: entry.fetch("path"), type: entry.fetch("type"), size: entry["size"], content_id: entry["content_id"])
      end
    end

    def children(revision_id, path)
      registered { @client.children(mirror_id, revision_id, path) }.map do |entry|
        Syrus::Host::ContentEntry.new(path: entry.fetch("path"), type: entry.fetch("type"), size: entry["size"], content_id: entry["content_id"])
      end
    end

    def read(revision_id, path)
      bytes, content_id = registered { @client.blob(mirror_id, revision_id, path) }
      Syrus::Host::ContentBlob.new(path: path, bytes: bytes, content_id: content_id)
    end

    def workspace_files(revision_id, paths:, max_bytes:, last_modified:, history_limit:)
      result = registered do
        @client.workspace_files(mirror_id, revision_id, paths: paths, max_bytes: max_bytes,
          last_modified: last_modified, history_limit: history_limit)
      end
      blobs = result.fetch("blobs").to_h do |path, blob|
        [ path, Syrus::Host::ContentBlob.new(path: path, bytes: Base64.strict_decode64(blob.fetch("bytes") || ""),
          size: blob.fetch("size"), truncated: blob.fetch("truncated"), content_id: blob["content_id"]) ]
      end
      dates = result.fetch("last_modified", {}).transform_values { |value| Time.zone.parse(value) }
      { blobs: blobs, last_modified: dates, history_incomplete: result.fetch("history_incomplete") }
    end

    def changes(base_id, head_id, patch: false)
      registered { @client.changes(mirror_id, base_id, head_id, patch: patch) }.map do |change|
        Syrus::Host::ContentChange.new(
          path: change.fetch("path"),
          status: change.fetch("status"),
          previous_path: change["previous_path"],
          additions: change["additions"],
          deletions: change["deletions"],
          patch: patch ? change["patch"] : nil,
          patch_status: change["patch_status"],
          patch_bytes: change["patch_bytes"]
        )
      end
    end

    def file_patch(base_id, head_id, path, previous_path: nil)
      registered { @client.file_patch(mirror_id, base_id, head_id, path, previous_path: previous_path) }
    end

    def file_patch_to(io, base_id, head_id, path, previous_path: nil)
      registered { @client.file_patch_to(io, mirror_id, base_id, head_id, path, previous_path: previous_path) }
    end

    def refs(pattern:, max_age:)
      registered { @client.refs(mirror_id, pattern: pattern, max_age: max_age) }.map do |ref|
        Syrus::Host::ContentRef.new(
          name: ref.fetch("name"),
          revision_id: ref.fetch("revision_id"),
          observed_at: Time.zone.parse(ref.fetch("observed_at"))
        )
      end
    end

    def relation(base_id, head_id)
      registered { @client.relation(mirror_id, base_id, head_id) }.to_sym
    end

    # No 250-commit cap here -- the mirror holds the full history locally.
    def history(base_id, head_id)
      result = registered { @client.history(mirror_id, base_id, head_id) }
      commits = result.fetch("commits").map do |commit|
        Syrus::Host::ContentCommit.new(
          sha: commit.fetch("sha"),
          message: commit["message"],
          authored_at: commit["authored_at"] && Time.zone.parse(commit["authored_at"])
        )
      end
      Syrus::Host::ContentCommitHistory.new(commits: commits, merge_base_id: result["merge_base_id"])
    end

    def divergence(base_id, head_id)
      result = registered { @client.divergence(mirror_id, base_id, head_id) }
      Syrus::Host::ContentDivergence.new(ahead: result.fetch("ahead"), behind: result.fetch("behind"))
    end

    def tree_sha(revision_id)
      registered { @client.tree_sha(mirror_id, revision_id) }
    end

    # Repository id as the mirror knows it. Public so adapters over this
    # provider (e.g. GitMirror::WorkspaceGitTransport, which builds a git URL
    # the JSON client never needs) can address the same repository without
    # re-deriving it.
    def mirror_id = @repository.id.to_s

    # Best-effort, explicit reactive registration: make sure the mirror
    # actually knows about this repository right now. Returns true if it
    # registered, false if there was no upstream source to register with.
    # `registered` below uses this on-demand, after a request has already
    # discovered the mirror doesn't have it; an adapter with no request of
    # its own to retry (WorkspaceGitTransport's git fetch, which the mirror
    # answers over its own git transport rather than this JSON client) calls
    # it directly instead.
    def register!
      source = Syrus::Host::ContentReader.upstream_source_for(@repository)
      return false unless source

      @client.register(mirror_id, source)
      true
    end

    private

    # After the mirror restarts it holds no credentials until the next sync
    # tick. Rather than send every read to the host until then, register this
    # repository on the spot and ask once more. If there is no upstream source
    # to register with, the original Unavailable stands and the chain moves on.
    def registered
      yield
    rescue Client::Unregistered
      # A successful registration response does not guarantee that the mirror
      # retained it. Avoid re-fetching credentials for every read when the
      # retry and later operations keep receiving the same answer.
      raise if @reactive_registration_attempted

      @reactive_registration_attempted = true
      raise unless register!

      yield
    end
  end
end
