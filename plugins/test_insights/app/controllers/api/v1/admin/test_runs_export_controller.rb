module Api
  module V1
    module Admin
      # GET /api/v1/admin/test_insights/runs?after=<id>&before=<id>
      #
      # Read-only, id-windowed bulk export of test-suite runs (one row per
      # grader run that reported JUnit results) for external delivery-flow
      # dashboards that keep their own copy: `after` is exclusive, `before`
      # inclusive, and a window spans at most MAX_SPAN ids. Rows are compact
      # arrays in `columns` order; times are epoch seconds (UTC).
      class TestRunsExportController < Syrus::Host::AdminController
        MAX_SPAN = 10_000
        COLUMNS = %w[id repository_id run_id grader_name total_count failed_count error_count duration_ms created_at].freeze

        def index
          after = integer(params[:after])
          before = integer(params[:before])
          unless after && before && after >= 0 && before > after && (before - after) <= MAX_SPAN
            return render_error("test_runs_export_window_invalid",
                                I18n.t("test_insights.export.invalid_window", max: MAX_SPAN), status: :bad_request)
          end

          rows = ::TestInsights::TestRun.where(id: (after + 1)..before).order(:id)
            .pluck(:id, :repository_id, :run_id, :grader_name, :total_count, :failed_count, :error_count, :duration_ms, :created_at)
            .map { |row| row[0..7] + [ row[8]&.to_i ] }
          render json: { v: 1, after: after, before: before, columns: COLUMNS, rows: rows }
        end

        private

        def integer(value)
          Integer(value.to_s, 10)
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
