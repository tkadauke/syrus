# Durable, authorization-scoped snapshot used by latency-sensitive readers of
# the default-branch `.syrus.yml`. Refreshing the snapshot is deliberately a
# separate operation: web requests only read it and enqueue bounded background
# work when it is cold.
class RepoDefaultBranchSyrusYmlCache
  NAMESPACE = "repo_default_branch_syrus_yml/v1".freeze
  FRESHNESS_INTERVAL = 5.minutes
  ENTRY_TTL = 1.hour
  REFRESH_DEDUPE_TTL = 1.minute

  Lookup = Data.define(:result, :source, :revision)

  def initialize(repository:, user:)
    @repository = repository
    @user = user
  end

  def lookup
    pointer = Rails.cache.read(pointer_key)
    return Lookup.new(result: nil, source: :cache_miss, revision: nil) unless pointer.is_a?(Hash)

    result = Rails.cache.read(entry_key(pointer.fetch("revision")))
    source = result ? :cache_hit : :cache_miss
    Lookup.new(result: result, source: source, revision: pointer["revision"])
  rescue StandardError => e
    Rails.logger.warn("[RepoDefaultBranchSyrusYmlCache] lookup failed for #{repository.slug}: #{e.class}: #{e.message}")
    Lookup.new(result: nil, source: :cache_unavailable, revision: nil)
  end

  def write(result:, revision:)
    return result unless result.determined?

    Rails.cache.write(entry_key(revision), result, expires_in: ENTRY_TTL)
    Rails.cache.write(pointer_key, { "revision" => revision }, expires_in: FRESHNESS_INTERVAL)
    result
  rescue StandardError => e
    Rails.logger.warn("[RepoDefaultBranchSyrusYmlCache] write failed for #{repository.slug}: #{e.class}: #{e.message}")
    result
  end

  def enqueue_refresh
    return false unless Rails.cache.write(refresh_key, true, unless_exist: true, expires_in: REFRESH_DEDUPE_TTL)

    RefreshRepoDefaultBranchSyrusYmlJob.perform_later(repository.id, user.id)
    true
  rescue StandardError => e
    Rails.logger.warn("[RepoDefaultBranchSyrusYmlCache] refresh enqueue failed for #{repository.slug}: #{e.class}: #{e.message}")
    false
  end

  private

  attr_reader :repository, :user

  def authorization_key
    [ repository.cache_key_with_version, user.cache_key_with_version, repository.default_branch ].join(":")
  end

  def pointer_key
    "#{NAMESPACE}/pointer/#{authorization_key}"
  end

  def entry_key(revision)
    "#{NAMESPACE}/entry/#{authorization_key}/#{revision}"
  end

  def refresh_key
    "#{NAMESPACE}/refresh/#{authorization_key}"
  end
end
