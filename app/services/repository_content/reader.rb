module RepositoryContent
  # The chain of providers for one repository. Built by RepositoryContent.for.
  #
  # Every read takes a Revision (from #resolve, or #revision for an id the
  # caller already knows is immutable) rather than a ref string, so the cache
  # can never mistake a moving branch name for a fixed point in history.
  class Reader
    CACHE_NAMESPACE = "repository_content/v1".freeze
    RESOLVE_CACHE_TTL = 1.hour
    CONTENT_CACHE_TTL = 1.day
    # Blobs above this are read through but not cached; the cache is for the
    # config files and manifests callers read over and over.
    MAX_CACHED_BLOB_BYTES = 256.kilobytes
    # Trees above this are read through but not cached.
    MAX_CACHED_TREE_ENTRIES = 20_000
    DEFAULT_MAX_FILES = 200

    # Metric label values for answers that did not come from a provider.
    CACHE_PROVIDER = "cache".freeze
    NO_PROVIDER = "none".freeze
    OUTCOME_FOR = {
      Unavailable => "unavailable",
      NoProvider => "unavailable",
      Unsupported => "unsupported",
      UnknownRevision => "unknown_revision"
    }.freeze

    attr_reader :repository, :user

    def initialize(repository:, user:)
      @repository = repository
      @user = user
    end

    # Turns a ref into a Revision. A resolution younger than `max_age`
    # seconds is reused; `max_age: 0` always asks the chain.
    def resolve(ref, max_age: DEFAULT_MAX_AGE)
      raise ArgumentError, "ref is required" if ref.blank?

      key = cache_key("resolve", ref)
      if max_age.to_i.positive? && (cached = cache.read(key))
        observed_at = Time.zone.parse(cached["observed_at"])
        if observed_at >= max_age.to_i.seconds.ago
          record(CACHE_PROVIDER, :resolve, "answered")
          return Revision.new(id: cached["id"], ref: ref, observed_at: observed_at)
        end
      end

      revision = through_chain(:resolve) { |provider| provider.resolve(ref, max_age: max_age.to_i) }
      revision = Revision.new(id: revision.id, ref: ref, observed_at: revision.observed_at || Time.current)
      cache.write(key, { "id" => revision.id, "observed_at" => revision.observed_at.iso8601(6) }, expires_in: RESOLVE_CACHE_TTL)
      revision
    end

    # Wraps a revision id the caller already holds (a commit SHA recorded on
    # a Run, say). Only for ids that came from the VCS -- never a branch name.
    def revision(id)
      id.is_a?(Revision) ? id : Revision.new(id: id)
    end

    # Every path in the revision, optionally narrowed by RepositoryContent::Glob
    # patterns.
    def tree(revision, glob: nil)
      id = revision_id(revision)
      key = cache_key("tree", id)
      entries = cache.read(key)&.map { |attrs| Entry.new(**attrs.symbolize_keys) }
      record(CACHE_PROVIDER, :tree, "answered") if entries
      unless entries
        entries = through_chain(:tree) { |provider| provider.tree(id) }
        if entries.size <= MAX_CACHED_TREE_ENTRIES
          cache.write(key, entries.map { |entry| entry.to_h.transform_keys(&:to_s) }, expires_in: CONTENT_CACHE_TTL)
        end
      end
      Glob.filter(glob, entries)
    end

    # Direct children of `path`, or of the snapshot root when path is blank.
    # Directory-scoped reads keep large source browsers incremental and avoid
    # recursive-tree limits imposed by hosting providers.
    def children(revision, path: "")
      id = revision_id(revision)
      path = path.to_s.delete_prefix("/").delete_suffix("/")
      if path.split("/").any? { |segment| segment.blank? || segment == "." || segment == ".." }
        raise ArgumentError, "invalid directory path"
      end
      key = cache_key("children", id, path)
      entries = cache.read(key)&.map { |attrs| Entry.new(**attrs.symbolize_keys) }
      record(CACHE_PROVIDER, :children, "answered") if entries
      unless entries
        entries = through_chain(:children) { |provider| provider.children(id, path) }
        cache.write(key, entries.map { |entry| entry.to_h.transform_keys(&:to_s) }, expires_in: CONTENT_CACHE_TTL)
      end
      entries
    end

    # The file at `path`. Raises NotFound when the revision has no such file.
    # `max_bytes` bounds what the caller receives; `size` still reports the
    # whole file.
    def read(revision, path, max_bytes: nil)
      id = revision_id(revision)
      path = normalize_path(path)
      key = cache_key("blob", id, path)

      blob = cached_blob(key, path) || begin
        fetched = through_chain(:read) { |provider| provider.read(id, path) }
        cache_blob(key, fetched)
        fetched
      rescue NotFound
        cache.write(key, { "missing" => true }, expires_in: CONTENT_CACHE_TTL)
        raise
      end

      truncate(blob, max_bytes)
    end

    # The file at `path`, or nil when the revision has no such file. Outages
    # still raise Unavailable -- only a confirmed absence becomes nil.
    def read_if_present(revision, path, max_bytes: nil)
      read(revision, path, max_bytes: max_bytes)
    rescue NotFound
      nil
    end

    # Every file matching `glob`, as { path => Blob }. Bounded by `max_files`
    # so a careless pattern cannot fan out into thousands of reads; raises
    # ArgumentError past it.
    def files(revision, glob:, max_files: DEFAULT_MAX_FILES, max_bytes: nil)
      entries = tree(revision, glob: glob).select(&:file?)
      if entries.size > max_files
        raise ArgumentError, "#{entries.size} files match #{glob.inspect}; more than max_files (#{max_files})"
      end

      entries.to_h { |entry| [ entry.path, read(revision, entry.path, max_bytes: max_bytes) ] }
    end

    def workspace_files(revision, paths:, max_bytes:, last_modified: false, history_limit: 25)
      id = revision_id(revision)
      paths = Array(paths).map { |path| normalize_path(path) }.uniq
      return { blobs: {}, last_modified: {}, history_incomplete: false } if paths.empty?

      through_chain(:workspace_files) do |provider|
        provider.workspace_files(id, paths: paths, max_bytes: max_bytes, last_modified: last_modified, history_limit: history_limit)
      end
    end

    # What `head` introduced since its merge base with `base` -- GitHub's
    # "Files changed" view, `git diff base...head`.
    def changes(base:, head:, patch: false)
      base_id = revision_id(base)
      head_id = revision_id(head)
      key = cache_key("changes", base_id, head_id, patch ? "patch" : "names")
      cached = cache.read(key)
      if cached
        record(CACHE_PROVIDER, :changes, "answered")
        return cached.map { |attrs| Change.new(**attrs.symbolize_keys) }
      end

      result = through_chain(:changes) { |provider| provider.changes(base_id, head_id, patch: patch) }
      cache.write(key, result.map { |change| change.to_h.transform_keys(&:to_s) }, expires_in: CONTENT_CACHE_TTL)
      result
    end

    # One path's patch at exact immutable revisions. This deliberately is not
    # cached: large review patches must never enter persisted/cache snapshots.
    def file_patch(base:, head:, path:, previous_path: nil)
      base_id = revision_id(base)
      head_id = revision_id(head)
      path = normalize_path(path)
      previous_path = normalize_path(previous_path) if previous_path.present?
      through_chain(:file_patch) { |provider| provider.file_patch(base_id, head_id, path, previous_path: previous_path) }
    end

    def file_patch_to(io, base:, head:, path:, previous_path: nil)
      base_id = revision_id(base)
      head_id = revision_id(head)
      path = normalize_path(path)
      previous_path = normalize_path(previous_path) if previous_path.present?
      through_chain(:file_patch_to) { |provider| provider.file_patch_to(io, base_id, head_id, path, previous_path: previous_path) }
    end

    # Movable refs matching `pattern`, in provider-defined newest-first order.
    def refs(pattern:, max_age: DEFAULT_MAX_AGE)
      raise ArgumentError, "pattern is required" if pattern.blank?

      through_chain(:refs) { |provider| provider.refs(pattern: pattern, max_age: max_age.to_i) }
    end

    # Describes head relative to base: identical, ahead, behind, or diverged.
    def relation(base:, head:)
      base_id = revision_id(base)
      head_id = revision_id(head)
      key = cache_key("relation", base_id, head_id)
      if (cached = cache.read(key))
        record(CACHE_PROVIDER, :relation, "answered")
        return cached.to_sym
      end

      result = through_chain(:relation) { |provider| provider.relation(base_id, head_id) }.to_sym
      cache.write(key, result.to_s, expires_in: CONTENT_CACHE_TTL)
      result
    end

    # The commits `head` introduced since its merge base with `base`
    # (three-dot, like #changes), newest-first, plus that merge base's
    # revision id.
    def history(base:, head:)
      base_id = revision_id(base)
      head_id = revision_id(head)
      key = cache_key("history", base_id, head_id)
      cached = cache.read(key)
      if cached
        record(CACHE_PROVIDER, :history, "answered")
        return commit_history_from_cache(cached)
      end

      result = through_chain(:history) { |provider| provider.history(base_id, head_id) }
      cache.write(key, commit_history_to_cache(result), expires_in: CONTENT_CACHE_TTL)
      result
    end

    # Commits reachable from one revision, newest-first. Unlike #history,
    # this does not require a merge base and therefore supports orphan refs.
    def commits(revision:, limit: 50)
      id = revision_id(revision)
      limit = Integer(limit)
      raise ArgumentError, "limit must be positive" unless limit.positive?

      through_chain(:commits) { |provider| provider.commits(id, limit: limit) }
    end

    # The id of a commit's root tree object -- what two revisions share when
    # they produced identical content, immutable per revision like #tree.
    def tree_sha(revision)
      id = revision_id(revision)
      key = cache_key("tree_sha", id)
      cached = cache.read(key)
      if cached
        record(CACHE_PROVIDER, :tree_sha, "answered")
        return cached
      end

      result = through_chain(:tree_sha) { |provider| provider.tree_sha(id) }
      cache.write(key, result, expires_in: CONTENT_CACHE_TTL)
      result
    end

    # Head relative to base as numeric commit counts (GitHub compare's
    # ahead_by/behind_by).
    def divergence(base:, head:)
      base_id = revision_id(base)
      head_id = revision_id(head)
      through_chain(:divergence) { |provider| provider.divergence(base_id, head_id) }
    end

    # The provider instances that will be asked, in order. Exposed for
    # diagnostics.
    def providers
      @providers ||= RepositoryContent.provider_classes_for(repository).filter_map do |klass|
        klass.build(repository: repository, user: user)
      rescue StandardError => e
        Rails.logger.warn("[RepositoryContent] #{klass.name} could not be built for #{repository.slug}: #{e.class}: #{e.message}")
        nil
      end
    end

    private

    def through_chain(operation)
      chain = providers
      if chain.empty?
        message = "no repository content provider serves #{repository.slug}"
        Rails.logger.error("[RepositoryContent] #{message}")
        record(NO_PROVIDER, operation, "unavailable")
        raise NoProvider, message
      end

      last_error = nil
      truncated = nil
      chain.each do |provider|
        key = metric_label(provider)
        begin
          result = yield(provider)
          record(key, operation, "answered")
          return result
        rescue NotFound
          record(key, operation, "not_found")
          raise
        rescue *FALL_THROUGH_ERRORS => e
          record(key, operation, e.is_a?(Truncated) ? "truncated" : OUTCOME_FOR.fetch(e.class, "unavailable"))
          truncated ||= e if e.is_a?(Truncated)
          last_error = e
        rescue StandardError => e
          record(key, operation, "error")
          Rails.logger.warn("[RepositoryContent] #{provider.class.name}##{operation} failed for #{repository.slug}: #{e.class}: #{e.message}")
          last_error = Unavailable.new("#{provider.class.display_name}: #{e.class}: #{e.message}")
        end
      end
      # A partial answer is more use than "unavailable" to a caller that can
      # show one, and no less of a failure to one that cannot.
      raise truncated || last_error
    end

    def cached_blob(key, path)
      cached = cache.read(key)
      return unless cached

      record(CACHE_PROVIDER, :read, cached["missing"] ? "not_found" : "answered")
      raise NotFound, "#{path} not found" if cached["missing"]

      Blob.new(path: path, bytes: cached["bytes"].unpack1("m0"), size: cached["size"], content_id: cached["content_id"])
    end

    def cache_blob(key, blob)
      return if blob.truncated || blob.bytes.bytesize > MAX_CACHED_BLOB_BYTES

      cache.write(key, { "bytes" => [ blob.bytes ].pack("m0"), "size" => blob.size, "content_id" => blob.content_id }, expires_in: CONTENT_CACHE_TTL)
    end

    def truncate(blob, max_bytes)
      return blob if max_bytes.nil? || blob.bytes.bytesize <= max_bytes

      # `bytes` is always binary (Blob forces ASCII-8BIT), where String#[]
      # counts bytes. safe_byteslice would transcode to UTF-8 and corrupt
      # binary content; Blob#text is where decoding happens.
      blob.with(bytes: blob.bytes[0, max_bytes], truncated: true)
    end

    # `authored_at` is usually already a plain string (neither Octokit nor
    # the mirror parses commit dates into Time), but cache it as one either
    # way -- the same care #resolve takes with `observed_at` -- since some
    # cache backends do not round-trip an arbitrary Time through their
    # serializer, and callers only ever format it for display.
    def commit_history_to_cache(history)
      {
        "commits" => history.commits.map { |commit| { "sha" => commit.sha, "message" => commit.message, "authored_at" => stringify_time(commit.authored_at) } },
        "merge_base_id" => history.merge_base_id
      }
    end

    def commit_history_from_cache(cached)
      commits = cached["commits"].map { |attrs| Commit.new(**attrs.symbolize_keys) }
      CommitHistory.new(commits: commits, merge_base_id: cached["merge_base_id"])
    end

    def stringify_time(value)
      value.respond_to?(:iso8601) ? value.iso8601(6) : value
    end

    def revision_id(revision)
      unless revision.is_a?(Revision)
        raise ArgumentError, "expected a RepositoryContent::Revision (use #resolve for refs or #revision for known ids), got #{revision.inspect}"
      end

      revision.id
    end

    def normalize_path(path)
      path.to_s.delete_prefix("/").tap { |normalized| raise ArgumentError, "path is required" if normalized.empty? }
    end

    # One count per provider asked and per cache hit, so "who answered?" is a
    # query rather than an inference: a read the mirror answered shows as
    # provider="git_mirror" outcome="answered"; one it could not, as its
    # fall-through outcome followed by the upstream's answer.
    # A provider's key names it on the counter. Counting must never be what
    # fails a read, so one without a key (a test double, a half-written
    # plugin) is labelled by class instead.
    def metric_label(provider)
      klass = provider.class
      klass.respond_to?(:provider_key) ? klass.provider_key : klass.name.to_s.demodulize.underscore.presence || "unknown"
    end

    def record(provider, operation, outcome)
      Syrus::Metrics.counter(:syrus_repository_content_reads_total)
        .increment(tags: { provider: provider.to_s, kind: operation.to_s, outcome: outcome })
    end

    def cache_key(*parts)
      [ CACHE_NAMESPACE, repository.id, *parts.map { |part| Digest::SHA256.hexdigest(part.to_s)[0, 32] } ].join("/")
    end

    def cache
      Rails.cache
    end
  end
end
