module App
  # Revision keys for the dashboard chrome caches.
  #
  # Two families:
  #
  # * Visibility revisions (global + per user) cover the stable chrome
  #   (preferences, panels, paths) and who can see which repository. They
  #   change rarely and are rewritten on every relevant commit.
  # * Count revisions (per repository and subject) cover the sidebar folder
  #   counts. Jobs and Workflows commit constantly -- heartbeats, poll
  #   bookkeeping, `entity_revision` bumps -- so these are written only for
  #   count-relevant changes (see `count_relevant_change?`) and coalesced to
  #   one write per key per `COUNT_REVISION_GRANULARITY`: a process skips a
  #   bucket it, or another process, already stamped. A coalesced write
  #   stores the bucket number rather than a fresh UUID, and readers fold the
  #   current bucket into the key while the revision is recent, so a change is
  #   visible to readers at most two buckets later.
  #
  # Counts additionally carry a coarse wall-clock bucket (`COUNTS_TTL`), so
  # time-driven folders ("stale after 7 days", "merged this week", stuck-run
  # thresholds) and inputs that never touch a Job or Workflow row roll over
  # without any invalidation at all.
  class DashboardChromeCache
    GLOBAL_REVISION_KEY = "dashboard_chrome:revision:global"
    COUNT_REVISION_GRANULARITY = 2 # seconds
    COUNTS_TTL = 30 # seconds
    COUNTS_EXPIRES_IN = (COUNTS_TTL * 2).seconds

    # Columns that change on nearly every commit without moving any dashboard
    # count: touches, optimistic revisions, poll/check bookkeeping, and worker
    # placement. Everything else is treated as count-relevant.
    COUNT_IRRELEVANT_COLUMNS = %w[
      updated_at entity_revision lock_version
      worker_hostname worker_storage_key last_workspace_hostname last_workspace_storage_key
    ].freeze
    COUNT_IRRELEVANT_COLUMN_PATTERN = /_(checked_at|poll_selected_at|polled_at)\z/

    @written_buckets = Concurrent::Map.new

    class << self
      def revision_for(user)
        [ Rails.cache.read(GLOBAL_REVISION_KEY) || "initial", Rails.cache.read(user_revision_key(user.id)) || "initial" ]
      end

      def count_revision_for(user:, repository_ids:, subject:, now: Time.current)
        subjects = Array(subject)
        repository_keys = Array(repository_ids).flat_map do |repository_id|
          subjects.map { |name| count_revision_key(repository_id, name) }
        end
        visibility_keys = [ GLOBAL_REVISION_KEY, user_revision_key(user.id) ]
        revisions = Rails.cache.read_multi(*visibility_keys, *repository_keys)
        current_bucket = count_bucket(now)

        [
          visibility_keys.map { |key| revisions.fetch(key, "initial") },
          repository_keys.map { |key| settled_count_revision(revisions.fetch(key, "initial"), current_bucket) },
          counts_ttl_bucket(now)
        ]
      end

      def invalidate_all!
        write_revision(GLOBAL_REVISION_KEY)
      end

      def invalidate_user!(user_or_id)
        user_id = user_or_id.respond_to?(:id) ? user_or_id.id : user_or_id
        write_revision(user_revision_key(user_id)) if user_id
      end

      def invalidate_counts!(repository_or_id, subjects:, now: Time.current)
        repository_id = repository_or_id.respond_to?(:id) ? repository_or_id.id : repository_or_id
        return unless repository_id

        bucket = count_bucket(now)
        # Another commit in this process already stamped this bucket; the
        # write would store the same value.
        keys = Array(subjects).map { |subject| count_revision_key(repository_id, subject) }
          .reject { |key| @written_buckets[key] == bucket }
        return if keys.empty?

        # Every process stamps the same bucket number, so a bucket another
        # process already stamped needs no second write. Those rewrites were
        # upserts of one hot row per repository and subject, sent by every
        # process that committed a Job in the bucket, and they queued on the
        # row's lock.
        stored = stored_values(keys)
        keys.each do |key|
          @written_buckets[key] = bucket if stored[key] == bucket || write_value(key, bucket)
        end
      end

      # `changed_columns` is the union of columns saved during the committed
      # transaction, or `:destroyed`. Nil/empty means a no-op save.
      def count_relevant_change?(changed_columns)
        return true if changed_columns == :destroyed
        return false if changed_columns.blank?

        changed_columns.any? do |column|
          !COUNT_IRRELEVANT_COLUMNS.include?(column) && !COUNT_IRRELEVANT_COLUMN_PATTERN.match?(column)
        end
      end

      def reset_coalescing!
        @written_buckets.clear
      end

      private

      # A revision written in the current or previous bucket may be followed
      # by more (coalesced, unwritten) changes in that bucket, so the reader
      # key also varies by the current bucket until the revision is two
      # buckets old. Every entry under the bare revision was computed after
      # its bucket closed.
      def settled_count_revision(revision, current_bucket)
        return revision unless revision.is_a?(Integer)
        return revision if revision < current_bucket - 1

        [ revision, current_bucket ]
      end

      def count_bucket(now)
        (now.to_f / COUNT_REVISION_GRANULARITY).floor
      end

      def counts_ttl_bucket(now)
        (now.to_f / COUNTS_TTL).floor
      end

      def write_revision(key)
        write_value(key, SecureRandom.uuid)
      end

      # What the shared store holds now. A request's local cache would answer
      # with what this request read earlier, which may since have changed.
      # Unreadable reads as unstamped, so the caller writes as it always did.
      def stored_values(keys)
        read = -> { Rails.cache.read_multi(*keys) }
        Rails.cache.respond_to?(:with_local_cache) ? Rails.cache.with_local_cache(&read) : read.call
      rescue StandardError => error
        Rails.logger.warn("Dashboard chrome cache revision read failed: #{error.class}: #{error.message}")
        {}
      end

      def write_value(key, value)
        Rails.cache.write(key, value)
      rescue StandardError => error
        Rails.logger.warn("Dashboard chrome cache invalidation skipped: #{error.class}: #{error.message}")
        false
      end

      def user_revision_key(user_id)
        "dashboard_chrome:revision:user:#{user_id}"
      end

      def count_revision_key(repository_id, subject)
        "dashboard_chrome:count_revision:repository:#{repository_id}:#{subject}"
      end
    end
  end
end
