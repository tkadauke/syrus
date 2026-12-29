require "digest"

module TestInsights
  class TestIdentity < ApplicationRecord
    self.table_name = "test_insight_identities"

    FINGERPRINT_SEPARATOR = "\0".freeze
    RECENT_FAILURE_WINDOW = 14.days
    HISTORY_LIMIT = 100
    LIST_LOOKBACK = 20
    INTERESTING_LIMIT = 10
    LATEST_CASE_QUERY_BATCH_SIZE = 100

    belongs_to :repository

    # Replaces the injected `Repository has_many :test_identities`: this
    # plugin owns the rows, so it owns the way to reach them.
    scope :for_repository, ->(repository) { where(repository_id: repository.is_a?(Syrus::Host::RepositoryRecord) ? repository.id : repository) }
    has_many :test_cases, class_name: "TestInsights::TestCase", dependent: :nullify
    has_many :runtime_summaries, class_name: "TestInsights::RuntimeSummary", foreign_key: :test_identity_id, dependent: :destroy

    validates :name, :suite_name, :fingerprint, presence: true
    validates :fingerprint, uniqueness: { scope: :repository_id }
    validates :last_status, inclusion: { in: TestCase::STATUSES }, allow_nil: true
    validates :last_duration_ms, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, allow_nil: true

    scope :search_by_name, ->(query) {
      pattern = "%#{sanitize_sql_like(query.to_s.strip)}%"
      where("test_insight_identities.name LIKE ? OR test_insight_identities.suite_name LIKE ? OR test_insight_identities.file_path LIKE ?", pattern, pattern, pattern)
    }

    def self.fingerprint_for(suite_name:, name:, file_path: nil)
      canonical_suite = Syrus::Host::TestCaseIdentity.canonical_suite(
        "suite_name" => suite_name, "name" => name, "file_path" => file_path
      )
      Digest::SHA256.hexdigest([ canonical_suite, name.to_s.strip ].join(FINGERPRINT_SEPARATOR))
    end

    def self.ensure_for_cases!(repository:, cases:)
      attrs_by_fingerprint = {}
      cases.each do |test_case|
        # Fingerprint on the untruncated suite_name/name -- the stored name is
        # truncated to fit the column below, but the identity key must not
        # depend on where that truncation happens to cut the string.
        canonical_suite = Syrus::Host::TestCaseIdentity.canonical_suite(test_case)
        fingerprint = fingerprint_for(suite_name: canonical_suite, name: test_case.name)
        attrs_by_fingerprint[fingerprint] ||= {
          repository_id: repository.id,
          fingerprint: fingerprint,
          suite_name: TestCase.truncate_string_column(canonical_suite),
          name: TestCase.truncate_string_column(test_case.name),
          file_path: TestCase.truncate_string_column(test_case.file_path),
          created_at: Time.current,
          updated_at: Time.current
        }
      end

      return {} if attrs_by_fingerprint.empty?

      existing = where(repository_id: repository.id, fingerprint: attrs_by_fingerprint.keys).index_by(&:fingerprint)
      missing_attrs = attrs_by_fingerprint.except(*existing.keys).values

      if missing_attrs.any?
        begin
          insert_all(missing_attrs)
        rescue ActiveRecord::RecordNotUnique
          # Another worker may have created the durable identity concurrently.
        end
      end

      where(repository_id: repository.id, fingerprint: attrs_by_fingerprint.keys).index_by(&:fingerprint)
    end

    def self.ensure_for_repository!(repository, index_search: true)
      rows = TestCase
        .where(repository_id: repository.id, test_identity_id: nil)
        .select(:id, :suite_name, :name, :file_path)
        .limit(20_000)
        .to_a
      return if rows.empty?

      identities = ensure_for_cases!(repository: repository, cases: rows)
      rows.group_by { |test_case| fingerprint_for(suite_name: test_case.suite_name, name: test_case.name, file_path: test_case.file_path) }.each do |fingerprint, test_cases|
        identity = identities[fingerprint]
        next unless identity

        TestCase.where(id: test_cases.map(&:id)).update_all(test_identity_id: identity.id, updated_at: Time.current)
      end

      refresh_many!(identities.values.map(&:id))
      IndexTestIdentitiesJob.perform_later(identities.values.map(&:id)) if index_search
    end

    def self.ensure_for_repository_later(repository)
      BackfillTestIdentitiesJob.perform_later(repository.id)
    end

    def self.refresh_many!(ids)
      ids = Array(ids).compact.uniq
      return if ids.empty?

      latest_by_identity_id = latest_cases_for(ids).index_by(&:test_identity_id)
      latest_status_times = latest_status_times_for(ids)
      recent_stats_by_identity_id = TestInsights::RecentStats.load(ids, lookback: LIST_LOOKBACK)
      failed_at_by_identity_id = latest_status_times.fetch(:failed)
      passed_at_by_identity_id = latest_status_times.fetch(:passed)
      now = Time.current

      updates = {}
      where(id: ids).select(:id, :file_path).find_each do |identity|
        latest = latest_by_identity_id[identity.id]
        next unless latest

        recent_stats = recent_stats_by_identity_id.fetch(identity.id)
        updates[identity.id] = {
          last_status: latest.status,
          last_seen_at: latest.created_at,
          last_failed_at: failed_at_by_identity_id[identity.id],
          last_passed_at: passed_at_by_identity_id[identity.id],
          last_duration_ms: latest.duration_ms,
          recent_sample_count: recent_stats.fetch(:total_count),
          recent_failed_count: recent_stats.fetch(:failed_count),
          recent_passed_count: recent_stats.fetch(:passed_count),
          recent_avg_duration_ms: recent_stats.fetch(:avg_duration_ms),
          file_path: identity.file_path.presence || latest.file_path,
          updated_at: now
        }
      end
      bulk_update_summary_columns!(updates)
    end

    # Summary refresh needs only these fields. The detail query reloads the
    # selected ids with associations, so avoid transferring output and
    # failure backtraces in every branch of the union.
    def self.latest_cases_for(ids)
      ids = Array(ids).filter_map { |id| Integer(id, exception: false) }.uniq
      return [] if ids.empty?

      ids.each_slice(LATEST_CASE_QUERY_BATCH_SIZE).flat_map do |slice|
        union_sql = slice.map do |identity_id|
          latest_case_sql(identity_id)
        end.join(" UNION ALL ")

        TestCase.find_by_sql(union_sql)
      end
    end

    def self.latest_case_sql(identity_id)
      table = TestCase.quoted_table_name
      identity_column = connection.quote_column_name(:test_identity_id)
      created_column = connection.quote_column_name(:created_at)
      id_column = connection.quote_column_name(:id)

      <<~SQL.squish
        SELECT *
        FROM (
          SELECT #{table}.#{id_column}, #{table}.#{identity_column}, #{table}.#{created_column},
                 #{table}.status, #{table}.duration_ms, #{table}.file_path
          FROM #{table}#{test_cases_latest_index_hint}
          WHERE #{table}.#{identity_column} = #{identity_id.to_i}
          ORDER BY #{table}.#{created_column} DESC, #{table}.#{id_column} DESC
          LIMIT 1
        ) #{table}
      SQL
    end

    def self.test_cases_latest_index_hint
      return "" unless connection.adapter_name.match?(/mysql/i)

      " FORCE INDEX (idx_test_cases_identity_created_id)"
    end

    def self.latest_status_times_for(ids)
      ids.each_slice(LATEST_CASE_QUERY_BATCH_SIZE).each_with_object({ failed: {}, passed: {} }) do |slice, result|
        rows = PerformanceLogging.phase("test_insights.latest_status_times", identity_count: slice.size) do
          sql = slice.product(%w[failed error passed]).map do |identity_id, status|
            latest_status_time_sql(identity_id, status)
          end.join(" UNION ALL ")
          connection.select_rows(sql)
        end

        rows.each do |identity_id, status, occurred_at|
          if status == "passed"
            result[:passed][identity_id] = occurred_at
          else
            previous = result[:failed][identity_id]
            result[:failed][identity_id] = occurred_at if previous.nil? || occurred_at > previous
          end
        end
      end
    end

    def self.latest_status_time_sql(identity_id, status)
      table = TestCase.quoted_table_name
      <<~SQL.squish
        SELECT * FROM (
          SELECT #{table}.#{connection.quote_column_name(:test_identity_id)},
                 #{table}.#{connection.quote_column_name(:status)},
                 #{table}.#{connection.quote_column_name(:created_at)}
          FROM #{table}#{TestCase.scored_status_created_index_hint}
          WHERE #{table}.#{connection.quote_column_name(:test_identity_id)} = #{identity_id.to_i}
            AND #{table}.#{connection.quote_column_name(:wip_repair_failure)} = #{connection.quote(false)}
            AND #{table}.#{connection.quote_column_name(:status)} = #{connection.quote(status)}
          ORDER BY #{table}.#{connection.quote_column_name(:created_at)} DESC
          LIMIT 1
        ) syrus_latest_status_time
      SQL
    end

    def self.bulk_update_summary_columns!(updates)
      return if updates.empty?

      columns = %i[
        last_status
        last_seen_at
        last_failed_at
        last_passed_at
        last_duration_ms
        recent_sample_count
        recent_failed_count
        recent_passed_count
        recent_avg_duration_ms
        file_path
        updated_at
      ]
      connection = self.connection

      updates.each_slice(200) do |slice|
        ids = slice.map { |id, _attrs| id.to_i }
        assignments = columns.map do |column|
          quoted_column = connection.quote_column_name(column)
          cases = slice.map do |id, attrs|
            "WHEN #{id.to_i} THEN #{connection.quote(attrs.fetch(column))}"
          end.join(" ")

          "#{quoted_column} = CASE #{connection.quote_column_name(:id)} #{cases} ELSE #{quoted_column} END"
        end

        connection.update(<<~SQL.squish)
          UPDATE #{quoted_table_name}
          SET #{assignments.join(", ")}
          WHERE #{connection.quote_column_name(:id)} IN (#{ids.join(", ")})
        SQL
      end
    end

    def self.interesting_for_repository(repository, query: nil, limit: INTERESTING_LIMIT)
      ensure_for_repository_later(repository) if TestIdentity.for_repository(repository).none?

      scope = TestIdentity.for_repository(repository)
      if query.present?
        scope = scope.search_by_name(query)
        return scope.order(last_seen_at: :desc, id: :desc).limit(limit)
      end

      interesting_ids = []
      append_interesting_ids(interesting_ids, recent_failure_ids(repository, limit: limit))
      append_interesting_ids(interesting_ids, flaky_ids(repository, limit: limit))
      append_interesting_ids(interesting_ids, slow_ids(repository, limit: limit))
      interesting_ids = interesting_ids.first(limit)

      identities_by_id = scope.where(id: interesting_ids).index_by(&:id)
      interesting_ids.filter_map { |id| identities_by_id[id] }
    end

    def self.recent_failure_ids(repository, limit:)
      TestIdentity.for_repository(repository)
        .where.not(last_failed_at: nil)
        .where("last_failed_at >= ?", RECENT_FAILURE_WINDOW.ago)
        .order(last_failed_at: :desc, id: :desc)
        .limit(limit)
        .pluck(:id)
    end

    def self.flaky_ids(repository, limit:)
      TestIdentity.for_repository(repository)
        .where.not(last_failed_at: nil)
        .where.not(last_passed_at: nil)
        .where("last_failed_at >= ? OR last_passed_at >= ?", RECENT_FAILURE_WINDOW.ago, RECENT_FAILURE_WINDOW.ago)
        .order(last_failed_at: :desc, last_passed_at: :desc, id: :desc)
        .limit(limit)
        .pluck(:id)
    end

    def self.slow_ids(repository, limit:)
      TestIdentity.for_repository(repository)
        .where.not(last_duration_ms: nil)
        .where("last_duration_ms >= ?", 1_000)
        .order(last_duration_ms: :desc, last_seen_at: :desc, id: :desc)
        .limit(limit)
        .pluck(:id)
    end

    def self.append_interesting_ids(target, ids)
      ids.each do |id|
        target << id unless target.include?(id)
      end
    end

    def recent_stats(lookback: LIST_LOOKBACK)
      cases = test_cases.scored.order(created_at: :desc).limit(lookback).pluck(:status, :duration_ms)
      total = cases.size
      failed = cases.count { |status, _duration| status == "failed" || status == "error" }
      passed = cases.count { |status, _duration| status == "passed" }
      durations = cases.filter_map { |_status, duration| duration }

      {
        total_count: total,
        failed_count: failed,
        passed_count: passed,
        failure_rate: total.positive? ? (failed.to_f / total) : 0.0,
        avg_duration_ms: durations.any? ? (durations.sum.to_f / durations.size).round : nil
      }
    end

    def persisted_recent_stats
      total = recent_sample_count.to_i
      failed = recent_failed_count.to_i
      passed = recent_passed_count.to_i

      if total.zero? && last_seen_at.present?
        failed = 1 if last_status.in?(%w[failed error])
        passed = 1 if last_status == "passed"
        total = [ failed + passed, 1 ].max
      end

      {
        total_count: total,
        failed_count: failed,
        passed_count: passed,
        failure_rate: total.positive? ? (failed.to_f / total) : 0.0,
        avg_duration_ms: recent_avg_duration_ms || last_duration_ms
      }
    end

    def interesting_reasons(stats: recent_stats)
      reasons = []
      reasons << "failing" if last_status.in?(%w[failed error]) || stats[:failed_count].positive?
      reasons << "flaky" if stats[:failed_count].positive? && stats[:passed_count].positive?
      reasons << "slow" if stats[:avg_duration_ms].to_i >= 1_000 || last_duration_ms.to_i >= 1_000
      reasons
    end

    def refresh_summary!
      latest = test_cases.order(created_at: :desc).first
      return unless latest

      stats = recent_stats
      update_columns(
        last_status: latest.status,
        last_seen_at: latest.created_at,
        last_failed_at: latest_failed_at,
        last_passed_at: latest_passed_at,
        last_duration_ms: latest.duration_ms,
        recent_sample_count: stats.fetch(:total_count),
        recent_failed_count: stats.fetch(:failed_count),
        recent_passed_count: stats.fetch(:passed_count),
        recent_avg_duration_ms: stats.fetch(:avg_duration_ms),
        file_path: file_path.presence || latest.file_path,
        updated_at: Time.current
      )
    end

    def latest_failed_at
      test_cases.scored.where(status: %w[failed error]).maximum(:created_at)
    end

    def latest_passed_at
      test_cases.where(status: "passed").maximum(:created_at)
    end
  end
end
