module Api
  module V1
    module Admin
      # GET /api/v1/admin/metrics_dashboard/samples?metrics=a,b&after=<epoch>&before=<epoch>
      #
      # Read-only bulk export of recorded samples for external dashboards that
      # keep their own history beyond this plugin's retention window. The window
      # is [after, before) in epoch seconds and spans at most MAX_SPAN; `metrics`
      # names at most MAX_METRICS metrics, so each request is an index range
      # scan on (metric, recorded_at). Samples are rolled up into STEP-second
      # buckets: one row per metric, label set and bucket with the average and
      # the maximum of the minute samples inside it.
      class MetricsDashboardSamplesController < Syrus::Host::AdminController
        MAX_SPAN = 6.hours.to_i
        MAX_METRICS = 20
        STEP = 300
        COLUMNS = %w[metric labels t avg max samples].freeze

        before_action :require_metrics_dashboard_enabled

        def index
          after = integer(params[:after])
          before = integer(params[:before])
          metrics = params[:metrics].to_s.split(",").map(&:strip).reject(&:empty?).uniq
          unless after && before && after >= 0 && before > after && (before - after) <= MAX_SPAN &&
                 metrics.any? && metrics.size <= MAX_METRICS
            return render_error("samples_export_request_invalid",
                                I18n.t("metrics_dashboard.export.invalid_request", max_span: MAX_SPAN, max_metrics: MAX_METRICS),
                                status: :bad_request)
          end

          render json: { v: 1, after: after, before: before, step: STEP, columns: COLUMNS, rows: rows(metrics, after, before) }
        end

        private

        def rows(metrics, after, before)
          buckets = Hash.new { |h, k| h[k] = [ 0.0, -Float::INFINITY, 0 ] }
          ::MetricsDashboard::Sample.where(metric: metrics, recorded_at: Time.at(after).utc...Time.at(before).utc)
            .pluck(:metric, :series_key, :labels, :value, :recorded_at)
            .each do |metric, series_key, labels, value, recorded_at|
              t = recorded_at.to_i / STEP * STEP
              acc = buckets[[ metric, series_key, t ]]
              acc[0] += value
              acc[1] = [ acc[1], value ].max
              acc[2] += 1
              acc[3] ||= labels || {}
            end
          buckets.sort_by { |(metric, series_key, t), _| [ metric, series_key, t ] }
            .map { |(metric, _series_key, t), (sum, max, count, labels)| [ metric, labels, t, (sum / count).round(4), max, count ] }
        end

        def integer(value)
          Integer(value.to_s, 10)
        rescue ArgumentError
          nil
        end

        def require_metrics_dashboard_enabled
          return if ::MetricsDashboard.enabled?

          render_error("plugin_disabled", I18n.t("api.plugins.disabled", plugin: "metrics_dashboard"), status: :not_found)
        end
      end
    end
  end
end
