module App
  # The Job detail payload's view of App::PreviewProjects. Resolving preview
  # projects reads the repository through RepositoryContent -- the default
  # branch, its `.syrus.yml` tree, and the Job branch's diff -- and on the
  # request path those reads cost seconds, at worst the 30s a provider took to
  # time out. Job detail polls, so it only reads this snapshot and refreshes it
  # in the background when it is cold or older than FRESH_FOR, the way
  # RepoDefaultBranchSyrusYmlCache serves the default-branch config.
  class PreviewProjectsSnapshot
    NAMESPACE = "app/preview_projects_snapshot/v1".freeze
    FRESH_FOR = 2.minutes
    ENTRY_TTL = 1.hour
    REFRESH_DEDUPE_TTL = 1.minute
    PENDING_REASON = "refresh_pending".freeze

    def self.for_job(job) = new(job).lookup
    def self.refresh!(job) = new(job).refresh!

    def initialize(job)
      @job = job
    end

    # A stale entry is still served while its refresh runs; only a cold one
    # reports the pending reason.
    def lookup
      entry = Rails.cache.read(key)
      enqueue_refresh if entry.nil? || entry["computed_at"].to_i < FRESH_FOR.ago.to_i
      entry ? result_from(entry) : PreviewProjects::Result.new(choices: [], unavailable_reason: PENDING_REASON)
    rescue StandardError => e
      Rails.logger.warn("[App::PreviewProjectsSnapshot] lookup failed for job #{job.id}: #{e.class}: #{e.message}")
      PreviewProjects::Result.new(choices: [], unavailable_reason: PENDING_REASON)
    end

    def refresh!
      result = PreviewProjects.for_job(job)
      Rails.cache.write(
        key,
        { "choices" => result.to_a, "unavailable_reason" => result.unavailable_reason, "computed_at" => Time.current.to_i },
        expires_in: ENTRY_TTL
      )
      result
    end

    def enqueue_refresh
      return false unless Rails.cache.write("#{key}/refresh", true, unless_exist: true, expires_in: REFRESH_DEDUPE_TTL)

      RefreshPreviewProjectsSnapshotJob.perform_later(job.id)
      true
    end

    private

    attr_reader :job

    def key
      [ NAMESPACE, job.id, job.repository.default_branch, job.effective_base_branch, job.branch_name ].join("/")
    end

    def result_from(entry)
      choices = Array(entry["choices"]).map { |row| PreviewProjects::Choice.new(**row.transform_keys(&:to_sym)) }
      PreviewProjects::Result.new(choices: choices, unavailable_reason: entry["unavailable_reason"])
    end
  end
end
