require_relative "spec_world"

# A repository content provider backed by an in-memory snapshot, for core
# specs. Core code reads repository files through RepositoryContent, whose
# real providers are plugins; stubbing through this keeps core specs passing
# when those plugins are removed (see bin/plugin-boundary-audit).
#
#   stub_repository_content(repository, files: { ".syrus.yml" => "grade: []" })
#   stub_repository_content(repository, ref: "release", files: { ... })
#   stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("rate limited"))
#   stub_repository_changes(repository, head: "feature", paths: %w[app/a.rb])
#   stub_repository_history(repository, base: "main", head: "feature", commits: [{ sha: "a" * 40, message: "m" }])
#   stub_repository_commits(repository, ref: "orphan", commits: [{ sha: "a" * 40, message: "m" }])
#
# Re-stubbing a ref points it at a new revision; the old revision stays
# readable, as a real commit would. A repository nothing has stubbed reads as
# empty. Once a repository has any stubbed ref, other refs are unknown.
class FakeRepositoryContentProvider
  include Syrus::Plugin::RepositoryContentProvider

  class << self
    def provider_key = "fake"
    def display_name = "Fake content"
    def role = :upstream

    # Serves every repository. One nothing has stubbed is empty -- no
    # .syrus.yml, no files -- which is what specs assumed before content
    # reads went through providers. A spec that wants "no provider serves
    # it" sets RepositoryContent.provider_classes_override = [].
    def available_for?(_repository)
      true
    end

    def build(repository:, user:)
      new(repository)
    end

    # { repository_id => { ref => { id:, files: { path => bytes } } } }
    def snapshots
      @snapshots ||= {}
    end

    # { revision_id => { files:, content_ids: } }, every revision ever stubbed
    def revisions
      @revisions ||= {}
    end

    # { head_revision_id => [paths] }
    def changed_paths
      @changed_paths ||= {}
    end

    # { [base_revision_id, head_revision_id] => { changes:, truncated: } }
    def diffs
      @diffs ||= {}
    end

    # { [base_revision_id, head_revision_id] => { history:, truncated: } }
    def histories
      @histories ||= {}
    end

    # { revision_id => [Commit] }
    def commits
      @commits ||= {}
    end

    # { revision_id => tree_sha }
    def tree_shas
      @tree_shas ||= {}
    end

    # Hook for forbid_repository_changes!.
    def changes_requested; end

    def failures
      @failures ||= {}
    end

    def calls
      @calls ||= []
    end

    def reset!
      @snapshots = {}
      @revisions = {}
      @changed_paths = {}
      @diffs = {}
      @histories = {}
      @commits = {}
      @tree_shas = {}
      @failures = {}
      @calls = []
    end
  end

  def initialize(repository)
    @repository = repository
  end

  def resolve(ref, max_age:)
    record(:resolve, ref)
    id = self.class.revisions.key?(ref) ? ref : snapshots.dig(ref, :id)
    id ||= empty_revision_for(ref) unless self.class.snapshots.key?(@repository.id)
    raise RepositoryContent::UnknownRevision, "unknown ref #{ref}" unless id

    RepositoryContent::Revision.new(id: id, ref: ref, observed_at: Time.current)
  end

  def tree(revision_id)
    record(:tree, revision_id)
    revision = revision_for(revision_id)
    entries = revision[:files].map do |path, bytes|
      RepositoryContent::Entry.new(path: path, size: bytes.bytesize, content_id: revision[:content_ids] ? Digest::SHA1.hexdigest(bytes) : nil)
    end
    raise RepositoryContent::Truncated.new("truncated", partial: entries) if revision[:truncated_tree]

    entries
  end

  def children(revision_id, directory)
    record(:children, revision_id, directory)
    prefix = directory.present? ? "#{directory}/" : ""
    entries = {}
    revision_for(revision_id)[:files].each do |path, bytes|
      next unless path.start_with?(prefix)

      relative = path.delete_prefix(prefix)
      name, remainder = relative.split("/", 2)
      child_path = prefix + name
      entries[child_path] ||= if remainder
        RepositoryContent::Entry.new(path: child_path, type: "directory")
      else
        RepositoryContent::Entry.new(path: child_path, size: bytes.bytesize, content_id: Digest::SHA1.hexdigest(bytes))
      end
    end
    entries.values
  end

  def read(revision_id, path)
    record(:read, revision_id, path)
    bytes = revision_for(revision_id)[:files][path]
    raise RepositoryContent::NotFound, "#{path} not found" unless bytes

    RepositoryContent::Blob.new(path: path, bytes: bytes, content_id: Digest::SHA1.hexdigest(bytes))
  end

  def workspace_files(revision_id, paths:, max_bytes:, last_modified:, history_limit:)
    revision = revision_for(revision_id)
    blobs = paths.to_h do |path|
      bytes = revision[:files][path]
      [ path, bytes && RepositoryContent::Blob.new(path: path, bytes: bytes.byteslice(0, max_bytes), size: bytes.bytesize, truncated: bytes.bytesize > max_bytes) ]
    end.compact
    commits = last_modified ? Array(self.class.commits[revision_id]) : []
    dates = {}
    commits.first(history_limit).each_cons(2) do |head, base|
      Array(self.class.diffs.dig([ base.sha, head.sha ], :changes)).each { |change| dates[change.path] ||= head.authored_at }
    end
    incomplete = commits.size > history_limit
    if last_modified && !incomplete && (root = commits.first(history_limit).last)
      paths.each { |path| dates[path] ||= root.authored_at }
    end
    { blobs: blobs, last_modified: dates, history_incomplete: incomplete }
  end

  # Paths registered with stub_repository_changes for the head revision, or
  # else a plain comparison of the two revisions' files.
  def changes(base_id, head_id, patch: false)
    record(:changes, base_id, head_id)
    self.class.changes_requested
    if (diff = self.class.diffs[[ base_id, head_id ]])
      changes = diff[:changes].map { |change| patch ? change : change.with(patch: nil) }
      raise RepositoryContent::Truncated.new("truncated", partial: changes) if diff[:truncated]

      return changes
    end
    base = revision_for(base_id)[:files]
    head = revision_for(head_id)[:files]
    if (paths = self.class.changed_paths[head_id])
      return paths.map { |path| RepositoryContent::Change.new(path: path, status: base.key?(path) ? "modified" : "added") }
    end

    (base.keys | head.keys).sort.filter_map do |path|
      if !base.key?(path) then RepositoryContent::Change.new(path: path, status: "added")
      elsif !head.key?(path) then RepositoryContent::Change.new(path: path, status: "deleted")
      elsif base[path] != head[path] then RepositoryContent::Change.new(path: path, status: "modified")
      end
    end
  end

  # An explicit stub_repository_history entry, or an empty history with
  # base itself as the merge base when nothing was stubbed.
  def history(base_id, head_id)
    record(:history, base_id, head_id)
    entry = self.class.histories[[ base_id, head_id ]]
    return RepositoryContent::CommitHistory.new(commits: [], merge_base_id: base_id) unless entry

    raise RepositoryContent::Truncated.new("truncated", partial: entry[:history]) if entry[:truncated]

    entry[:history]
  end

  def commits(revision_id, limit:)
    record(:commits, revision_id, limit)
    Array(self.class.commits[revision_id]).first(limit)
  end

  # The tree SHA stubbed for this revision with stub_repository_tree_sha, or
  # Unsupported -- the default every real provider falls back to -- when
  # nothing has stubbed one.
  def tree_sha(revision_id)
    record(:tree_sha, revision_id)
    self.class.tree_shas.fetch(revision_id) { raise RepositoryContent::Unsupported, "no tree sha stubbed for #{revision_id}" }
  end

  private

  def record(operation, *args)
    failure = self.class.failures[@repository.id]
    raise failure if failure

    self.class.calls << [ operation, *args ]
  end

  def snapshots
    self.class.snapshots.fetch(@repository.id, {})
  end

  # A repository nothing has stubbed has one empty revision per ref.
  def empty_revision_for(ref)
    id = Digest::SHA1.hexdigest([ @repository.id, ref, "empty" ].inspect)
    self.class.revisions[id] ||= { files: {}, content_ids: true }
    id
  end

  def revision_for(revision_id)
    self.class.revisions[revision_id] || raise(RepositoryContent::UnknownRevision, "unknown revision #{revision_id}")
  end
end

module RepositoryContentHelpers
  # `content_ids: false` models a VCS without content addresses: tree entries
  # then carry no content_id.
  # `truncated_tree: true` makes the tree come back as a Truncated partial
  # answer, the way GitHub reports a very large tree.
  def stub_repository_content(repository, files:, ref: repository.default_branch, content_ids: true, truncated_tree: false)
    use_fake_repository_content!
    files = files.transform_values(&:to_s)
    id = Digest::SHA1.hexdigest([ repository.id, ref, files.to_a, content_ids, truncated_tree ].inspect)
    FakeRepositoryContentProvider.revisions[id] = { files: files, content_ids: content_ids, truncated_tree: truncated_tree }
    FakeRepositoryContentProvider.snapshots[repository.id] ||= {}
    FakeRepositoryContentProvider.snapshots[repository.id][ref] = { id: id, files: files }
    RepositoryContent::Revision.new(id: id, ref: ref)
  end

  # Points `head` at a revision whose change set against any base is exactly
  # `paths`. The base ref keeps whatever it was stubbed with.
  def stub_repository_changes(repository, head:, paths:, files: paths.index_with("changed"))
    revision = stub_repository_content(repository, ref: head, files: files)
    FakeRepositoryContentProvider.changed_paths[revision.id] = paths
    revision
  end

  # The changes between two refs, given the way GitHub's compare API reports
  # files ({ path:, status:, additions:, deletions:, patch: }, with
  # "removed"/"copied"/"changed" statuses). `truncated: true` makes the fake
  # raise RepositoryContent::Truncated with them as the partial answer.
  def stub_repository_diff(repository, base:, head:, files:, truncated: false)
    use_fake_repository_content!
    base_id = ensure_fake_ref(repository, base)
    head_id = ensure_fake_ref(repository, head)
    changes = files.map do |file|
      status = { "removed" => "deleted", "copied" => "added", "changed" => "modified" }.fetch(file[:status].to_s, file[:status].to_s)
      RepositoryContent::Change.new(path: file[:path], status: status, previous_path: file[:previous_path],
                                    additions: file[:additions], deletions: file[:deletions], patch: file[:patch],
                                    patch_status: file[:patch_status], patch_bytes: file[:patch_bytes])
    end
    FakeRepositoryContentProvider.diffs[[ base_id, head_id ]] = { changes: changes, truncated: truncated }
  end

  # The commits between two refs, given the way callers already shaped
  # GithubClient#compare_commits results ({ sha:, message:, date: }).
  # `truncated: true` makes the fake raise RepositoryContent::Truncated with
  # it as the partial answer. `resolve_refs: false` treats `base`/`head` as
  # revision ids a caller already holds (RepositoryContent#revision, no
  # #resolve round trip) rather than refs to look up.
  def stub_repository_history(repository, base:, head:, commits: [], merge_base_sha: nil, truncated: false, resolve_refs: true)
    use_fake_repository_content!
    base_id = resolve_refs ? ensure_fake_ref(repository, base) : base
    head_id = resolve_refs ? ensure_fake_ref(repository, head) : head
    history_commits = commits.map { |commit| RepositoryContent::Commit.new(sha: commit[:sha], message: commit[:message], authored_at: commit[:date]) }
    history = RepositoryContent::CommitHistory.new(commits: history_commits, merge_base_id: merge_base_sha)
    FakeRepositoryContentProvider.histories[[ base_id, head_id ]] = { history: history, truncated: truncated }
    history
  end

  # Commits reachable from one ref, including an orphan branch with no merge
  # base against the repository default branch.
  def stub_repository_commits(repository, ref:, commits: [])
    use_fake_repository_content!
    revision_id = ensure_fake_ref(repository, ref)
    FakeRepositoryContentProvider.commits[revision_id] = commits.map do |commit|
      RepositoryContent::Commit.new(sha: commit[:sha], message: commit[:message], authored_at: commit[:date])
    end
  end

  # Fails the example the moment anything asks for changes -- as an RSpec
  # expectation, so code that rescues StandardError cannot hide it.
  def forbid_repository_changes!
    use_fake_repository_content!
    expect(FakeRepositoryContentProvider).not_to receive(:changes_requested)
  end

  def ensure_fake_ref(repository, ref)
    existing = FakeRepositoryContentProvider.snapshots.dig(repository.id, ref, :id)
    existing || stub_repository_content(repository, ref: ref, files: {}).id
  end

  # The tree SHA #tree_sha reports for `revision_id` -- an opaque commit id,
  # not necessarily one stubbed via stub_repository_content.
  def stub_repository_tree_sha(revision_id, tree_sha)
    use_fake_repository_content!
    FakeRepositoryContentProvider.tree_shas[revision_id] = tree_sha
  end

  def stub_repository_content_failure(repository, error)
    use_fake_repository_content!
    FakeRepositoryContentProvider.failures[repository.id] = error
  end

  def use_fake_repository_content!
    RepositoryContent.provider_classes_override = [ FakeRepositoryContentProvider ]
  end

  # A scripted repository_content_provider that only answers #divergence (or
  # raises), standing in for git_mirror/github_host in specs that exercise a
  # provider-first / bare-clone-fallback path (e.g. CommitsBehindCalculator)
  # without wiring up a real provider plugin.
  def stub_repository_divergence_provider(behind:, ahead: 0, error: nil, role: :upstream)
    provider = Class.new do
      include Syrus::Plugin::RepositoryContentProvider

      define_singleton_method(:provider_key) { "scripted_divergence" }
      define_singleton_method(:display_name) { "Scripted Divergence" }
      define_singleton_method(:role) { role }
      define_singleton_method(:available_for?) { |_repository| true }
      define_singleton_method(:build) { |repository:, user:| new }
      define_singleton_method(:name) { "ScriptedDivergenceProvider" }

      if error
        define_method(:divergence) { |_base_id, _head_id| raise error }
      else
        define_method(:divergence) { |_base_id, _head_id| RepositoryContent::Divergence.new(ahead: ahead, behind: behind) }
      end
    end
    RepositoryContent.provider_classes_override = [ provider ]
    provider
  end
end

RSpec.configure do |config|
  config.include RepositoryContentHelpers
end

# Every spec reads repository content through the fake unless it opts out
# (`RepositoryContent.provider_classes_override = nil`, as a provider
# plugin's own specs do). Core code must never depend on a particular
# provider plugin -- they are removable -- and a repository nothing has
# stubbed then reads as "no provider serves it", which every caller already
# treats as unavailable. Without this, any spec that doubles GithubClient
# and happens to build a Workflow (which reads .syrus.yml) would hand the
# double calls it does not expect.
SpecWorld.part(:repository_content, leave: proc {
  RepositoryContent.provider_classes_override = nil
  FakeRepositoryContentProvider.reset!
}) do
  RepositoryContent.provider_classes_override = [ FakeRepositoryContentProvider ]
end
