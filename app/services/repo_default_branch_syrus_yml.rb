# Shared loader for the repository's default-branch `.syrus.yml`, read
# through RepositoryContent at workflow-instantiation time (before the
# workflow workspace is cloned). Centralizes the read and SyrusYml parse that
# the core review, grade, and coverage plans each used to duplicate --
# each doing its own independent GitHub round-trip for the identical file at
# the identical ref. Workflows::Base resolves this once per workflow
# instantiation and threads the Result through each Repo*Plan.from_syrus_yml
# adapter instead of letting every helper call its own Repo*Plan.for_job.
class RepoDefaultBranchSyrusYml
  CONFIG_FILE = SyrusYml::CONFIG_FILE

  # `config` is the parsed SyrusYml::Config, or nil when there is none -- see
  # `outcome` for which kind of none, and `note` for why.
  #
  # `outcome` is the part that matters for safety. It separates "the
  # repository has no .syrus.yml" from "we could not find out":
  #
  #   :loaded       parsed successfully; `config` is set
  #   :absent       the file genuinely does not exist
  #   :invalid      the file exists but did not parse
  #   :unavailable  we could not read it -- no credentials, a rate limit, a
  #                 5xx, a timeout, no content provider, an unknown default
  #                 branch
  #
  # Every non-loaded outcome used to look identical (config: nil), so a
  # rate-limited read at workflow creation was indistinguishable from a repo
  # with no graders, and the workflow was built without a grade loop. Callers
  # that only display config can keep reading `config`; anything that makes a
  # safety decision from it must check `determined?` first.
  #
  # `outcome` defaults from `config` so existing constructions keep their
  # meaning: a Result built with `config: nil` still reads as absent.
  Result = Data.define(:config, :source, :note, :outcome) do
    def initialize(config:, source:, note:, outcome: nil)
      super(config:, source:, note:, outcome: outcome || (config ? :loaded : :absent))
    end

    def loaded? = outcome == :loaded
    def absent? = outcome == :absent

    # Invalid content is safe to snapshot because it is an answer about one
    # immutable revision, even though callers must not treat it as usable
    # configuration. Only transient inability to read the repository should
    # leave the cache cold.
    def cacheable? = outcome != :unavailable

    # True when we positively know what the repository has: a parsed config,
    # or a confirmed absence. False when we could not read it or it did not
    # parse -- the cases where acting on `config: nil` would be a guess.
    def determined? = loaded? || absent?
  end

  # Inside RequestLookupMemo.with (confirming a chat proposal), each Job and
  # Workflow the request creates resolved this file again -- seven times per
  # Job. The answer is about the repository's default branch, which the
  # request does not move, so it is resolved once per repository and user. An
  # :unavailable answer is never memoized: the next caller tries again.
  def self.for_job(job)
    memoized(job.repository_id, job.user_id) { new(repository: job.repository, user: job.user).resolve }
  end

  def self.memoized(repository_id, user_id, &)
    RequestLookupMemo.fetch(:default_branch_syrus_yml, [ repository_id, user_id ], keep: ->(result) { result.try(:cacheable?) }, &)
  end

  # For display on latency-sensitive request paths such as Job detail: the
  # last snapshot RepoDefaultBranchSyrusYmlCache holds, never an inline read.
  # On a miss it schedules a refresh and answers :unavailable, so nothing may
  # make a safety decision from it (see Result#determined?).
  def self.cached_for_job(job)
    cache = RepoDefaultBranchSyrusYmlCache.new(repository: job.repository, user: job.user)
    lookup = cache.lookup
    return lookup.result if lookup.result

    cache.enqueue_refresh
    Result.new(config: nil, source: "none", note: "refresh pending", outcome: :unavailable)
  end

  def initialize(repository:, user:)
    @repository = repository
    @user = user
  end

  def resolve
    self.class.memoized(repository&.id, user&.id) { read_and_parse }
  end

  private

  def read_and_parse
    content = RepositoryContent.for(repository, user: user)
    revision = content.resolve(repository.default_branch)
    blob = content.read_if_present(revision, CONFIG_FILE)
    # nil is a provider answering "no such file at this revision" -- the one
    # case that is a real absence rather than a failure to look.
    return cache(Result.new(config: nil, source: "none", note: "no .syrus.yml", outcome: :absent), revision) unless blob

    config = SyrusYml.new(blob.text).parse
    cache(Result.new(config: config, source: ".syrus.yml", note: nil, outcome: :loaded), revision)
  rescue SyrusYml::ParseError => e
    cache(Result.new(config: nil, source: ".syrus.yml", note: e.message, outcome: :invalid), revision)
  rescue StandardError => e
    Rails.logger.warn("[RepoDefaultBranchSyrusYml] unavailable for #{repository.slug}: #{e.class}: #{e.message}")
    unavailable(note: e.message)
  end

  attr_reader :repository, :user

  def unavailable(note:)
    Result.new(config: nil, source: "none", note: note, outcome: :unavailable)
  end

  def cache(result, revision)
    RepositoryConfigIssue.observe_config!(repository, result)
    RepoDefaultBranchSyrusYmlCache.new(repository: repository, user: user)
      .write(result: result, revision: revision.id)
  end
end
