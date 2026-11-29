module TestInsights
  class RuntimeSummary < Syrus::Host::Record
    self.table_name = "test_insight_runtime_summaries"

    ALL_GRADERS = "__all__".freeze
    RECENT_100_WINDOW = "recent_100".freeze
    WINDOW_SIZE = 100
    RUNTIME_QUERY_BATCH_SIZE = 100
    REFRESH_INTERVAL = 6.hours
    RefreshResult = Data.define(:identity_count, :sample_count, :summary_count)

    belongs_to :repository
    belongs_to :test_identity

    validates :grader_name, :window, presence: true
    validates :sample_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
    validates :avg_duration_ms, :p50_duration_ms, :p95_duration_ms, :min_duration_ms, :max_duration_ms,
              numericality: { only_integer: true, greater_than_or_equal_to: 0 }, allow_nil: true

    class << self
      def refresh_many!(identity_ids, grader_names: nil)
        identity_ids = Array(identity_ids).compact.uniq
        return RefreshResult.new(identity_count: 0, sample_count: 0, summary_count: 0) if identity_ids.empty?

        identities = TestIdentity.where(id: identity_ids).pluck(:id, :repository_id).to_h
        return RefreshResult.new(identity_count: 0, sample_count: 0, summary_count: 0) if identities.empty?

        refreshed_grader_names = summary_grader_names(identities.keys, grader_names: grader_names)
        transaction do
          delete_stale_summaries!(identities.keys, refreshed_grader_names)
          rows, sample_count = summary_rows(identities, refreshed_grader_names)
          upsert_all(rows, **summary_upsert_options) if rows.any?
          RefreshResult.new(identity_count: identities.size, sample_count: sample_count, summary_count: rows.size)
        end
      end

      # The identities whose recent-100 summaries for this grader (and for all
      # graders) are missing or older than REFRESH_INTERVAL. One new sample
      # moves a 100-sample window by about one percent, so recomputing every
      # identity after every grader run bought almost nothing, and the
      # history reads behind it were the largest consumer of production MySQL
      # time (well over a CPU-core of continuous query time). Identities with
      # no summary yet are always due.
      def identity_ids_due_for_refresh(identity_ids, grader_name:, now: Time.current)
        identity_ids = Array(identity_ids).compact.uniq
        return identity_ids if identity_ids.empty?

        graders = [ ALL_GRADERS, grader_name ].compact_blank.uniq
        fresh = identity_ids.each_slice(1_000).flat_map do |slice|
          where(test_identity_id: slice, window: RECENT_100_WINDOW, grader_name: graders)
            .where("updated_at >= ?", now - REFRESH_INTERVAL)
            .group(:test_identity_id)
            .having("COUNT(DISTINCT grader_name) = ?", graders.size)
            .pluck(:test_identity_id)
        end.to_set
        identity_ids.reject { |id| fresh.include?(id) }
      end

      private

      def summary_upsert_options
        return {} unless connection.supports_insert_conflict_target?

        { unique_by: "idx_test_runtime_summary_identity_grader_window" }
      end

      def summary_grader_names(identity_ids, grader_names:)
        names = Array(grader_names).compact_blank.uniq
        names = grader_names_for_identities(identity_ids) if names.empty?
        [ ALL_GRADERS, *names ].uniq
      end

      def grader_names_for_identities(identity_ids)
        TestCase
          .joins(:test_run)
          .where(test_identity_id: identity_ids)
          .distinct
          .pluck("test_insight_runs.grader_name")
          .compact_blank
      end

      def delete_stale_summaries!(identity_ids, grader_names)
        where(test_identity_id: identity_ids, window: RECENT_100_WINDOW, grader_name: grader_names).delete_all
      end

      def summary_rows(identities, grader_names)
        now = Time.current
        rows_by_scope = bounded_duration_rows_by_scope(identities.keys, grader_names)

        rows = identities.flat_map do |identity_id, repository_id|
          grader_names.filter_map do |grader_name|
            rows = rows_by_scope.fetch([ identity_id, grader_name ], [])
            summary_row(
              repository_id: repository_id,
              test_identity_id: identity_id,
              grader_name: grader_name,
              rows: rows,
              now: now
            )
          end
        end
        processed_sample_count = rows_by_scope.each_value
          .flat_map { |duration_rows| duration_rows.map { |row| row.fetch(:id) } }
          .uniq
          .size
        [ rows, processed_sample_count ]
      end

      def summary_row(repository_id:, test_identity_id:, grader_name:, rows:, now:)
        durations = rows.map { |row| row.fetch(:duration_ms) }.sort
        return if durations.empty?

        {
          repository_id: repository_id,
          test_identity_id: test_identity_id,
          grader_name: grader_name,
          window: RECENT_100_WINDOW,
          sample_count: durations.size,
          avg_duration_ms: (durations.sum.to_f / durations.size).round,
          p50_duration_ms: percentile(durations, 0.50),
          p95_duration_ms: percentile(durations, 0.95),
          min_duration_ms: durations.first,
          max_duration_ms: durations.last,
          last_observed_at: rows.map { |row| row.fetch(:created_at) }.max,
          created_at: now,
          updated_at: now
        }
      end

      def bounded_duration_rows_by_scope(identity_ids, grader_names)
        result = Hash.new { |hash, key| hash[key] = [] }
        load_all_grader_duration_rows(result, identity_ids) if grader_names.include?(ALL_GRADERS)

        named_graders = grader_names - [ ALL_GRADERS ]
        load_named_grader_duration_rows(result, identity_ids, named_graders) if named_graders.any?

        result
      end

      def load_all_grader_duration_rows(result, identity_ids)
        identity_ids.each_slice(RUNTIME_QUERY_BATCH_SIZE).flat_map do |slice|
          select_bounded_duration_rows(
            slice.map { |identity_id| all_grader_duration_sql(identity_id) }.join(" UNION ALL ")
          )
        end
          .each do |id, identity_id, duration_ms, created_at|
            result[[ identity_id, ALL_GRADERS ]] << { id: id, duration_ms: duration_ms, created_at: created_at }
          end
      end

      def load_named_grader_duration_rows(result, identity_ids, grader_names)
        identity_ids.product(grader_names).each_slice(RUNTIME_QUERY_BATCH_SIZE).flat_map do |pairs|
          eligible_pairs = denormalized_window_eligible_pairs(pairs)
          fast_pairs, legacy_pairs = pairs.partition { |pair| eligible_pairs.include?(pair) }
          select_bounded_duration_rows(
            [
              *fast_pairs.map { |identity_id, grader_name| named_grader_duration_sql(identity_id, grader_name) },
              *legacy_pairs.map { |identity_id, grader_name| legacy_named_grader_duration_sql(identity_id, grader_name) }
            ].join(" UNION ALL ")
          )
        end
          .each do |id, identity_id, grader_name, duration_ms, created_at|
            result[[ identity_id, grader_name ]] << { id: id, duration_ms: duration_ms, created_at: created_at }
          end
      end

      def select_bounded_duration_rows(sql)
        return [] if sql.blank?

        connection.select_rows(sql)
      end

      def all_grader_duration_sql(identity_id)
        scope = bounded_duration_scope(identity_id)
          .select(
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:id)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:test_identity_id)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:duration_ms)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:created_at)}"
          )

        "SELECT * FROM (#{scope.to_sql}) syrus_runtime_cases"
      end

      def named_grader_duration_sql(identity_id, grader_name)
        scope = bounded_duration_scope(identity_id, named_grader: true)
          .where(grader_name: grader_name)
          .select(
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:id)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:test_identity_id)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:grader_name)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:duration_ms)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:created_at)}"
          )

        "SELECT * FROM (#{scope.to_sql}) syrus_runtime_cases"
      end

      def legacy_named_grader_duration_sql(identity_id, grader_name)
        scope = bounded_duration_scope(identity_id)
          .joins(:test_run)
          .where(test_insight_runs: { grader_name: grader_name })
          .select(
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:id)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:test_identity_id)}",
            "#{TestInsights::TestRun.quoted_table_name}.#{TestInsights::TestRun.connection.quote_column_name(:grader_name)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:duration_ms)}",
            "#{TestCase.quoted_table_name}.#{TestCase.connection.quote_column_name(:created_at)}"
          )

        "SELECT * FROM (#{scope.to_sql}) syrus_runtime_cases"
      end

      # A partial backfill is safe once the latest possible 100 samples contain
      # no unfilled rows. Older NULL rows cannot displace that complete window.
      #
      # Asked as "find the 100th-newest filled sample, then is any unfilled row
      # at least that new?" rather than "sort this identity's filled and
      # unfilled rows together": `grader_name = ? OR grader_name IS NULL` cannot
      # be read in order from the (identity, grader_name, created_at) index, so
      # MySQL sorted the identity's whole history on every refresh (about 27
      # seconds per call in production). Both probes here are bounded index
      # range reads. A tie on created_at counts as unfilled, which only sends
      # the pair down the exact legacy path.
      def denormalized_window_eligible_pairs(pairs)
        thresholds = window_threshold_times(pairs)
        blocked = pairs_with_recent_unfilled_rows(pairs, thresholds)
        (pairs - blocked).to_set
      end

      def window_threshold_times(pairs)
        sql = pairs.map do |identity_id, grader_name|
          scope = TestCase
            .from("#{TestCase.quoted_table_name}#{test_cases_runtime_index_hint(named_grader: true)}")
            .where(test_identity_id: identity_id, grader_name: grader_name)
            .where.not(duration_ms: nil)
            .order(created_at: :desc, id: :desc)
            .offset(WINDOW_SIZE - 1)
            .limit(1)
            .select(
              "#{TestCase.quoted_table_name}.#{connection.quote_column_name(:test_identity_id)}",
              "#{connection.quote(grader_name)} AS grader_name",
              "#{TestCase.quoted_table_name}.#{connection.quote_column_name(:created_at)}"
            )
          "SELECT * FROM (#{scope.to_sql}) syrus_window_thresholds"
        end.join(" UNION ALL ")

        connection.select_rows(sql).to_h { |identity_id, grader_name, created_at| [ [ identity_id, grader_name ], created_at ] }
      end

      def pairs_with_recent_unfilled_rows(pairs, thresholds)
        sql = pairs.map do |identity_id, grader_name|
          scope = TestCase
            .from("#{TestCase.quoted_table_name}#{test_cases_runtime_index_hint(named_grader: true)}")
            .where(test_identity_id: identity_id, grader_name: nil)
            .where.not(duration_ms: nil)
            .limit(1)
            .select(
              "#{TestCase.quoted_table_name}.#{connection.quote_column_name(:test_identity_id)}",
              "#{connection.quote(grader_name)} AS grader_name"
            )
          threshold = thresholds[[ identity_id, grader_name ]]
          scope = scope.where(created_at: threshold..) if threshold
          "SELECT * FROM (#{scope.to_sql}) syrus_unfilled_probe"
        end.join(" UNION ALL ")

        connection.select_rows(sql).map { |identity_id, grader_name| [ identity_id, grader_name ] }
      end

      def bounded_duration_scope(identity_id, named_grader: false)
        TestCase
          .from("#{TestCase.quoted_table_name}#{test_cases_runtime_index_hint(named_grader: named_grader)}")
          .where(test_identity_id: identity_id)
          .where.not(duration_ms: nil)
          .order(created_at: :desc, id: :desc)
          .limit(WINDOW_SIZE)
      end

      def test_cases_runtime_index_hint(named_grader: false)
        return "" unless connection.adapter_name.match?(/mysql/i)

        index = named_grader ? "idx_test_cases_identity_grader_created_id" : "idx_test_cases_identity_created_id"
        " FORCE INDEX (#{index})"
      end

      def percentile(sorted_values, percentile)
        sorted_values[[ (sorted_values.size * percentile).ceil - 1, 0 ].max]
      end
    end
  end
end
