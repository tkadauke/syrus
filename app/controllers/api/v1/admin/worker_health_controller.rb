module Api
  module V1
    module Admin
      class WorkerHealthController < BaseController
        rescue_from ArgumentError do |error|
          render_error("worker_health_range_invalid", error.message, status: :bad_request)
        end

        def show
          render json: ::Admin::WorkerHealthPayload.new(
            hostname: params[:hostname],
            since: params[:since],
            until_time: params[:until],
            sample_limit_per_host: params.fetch(:sample_limit_per_host, ::Admin::WorkerHealthPayload::SAMPLE_LIMIT_PER_HOST),
            minute_bucket_window_minutes: params.fetch(
              :minute_bucket_window_minutes,
              ::Admin::WorkerHealthPayload::DEFAULT_MINUTE_BUCKET_WINDOW / 1.minute
            ),
            include_raw_metrics: params.key?(:include_raw_metrics) && ActiveModel::Type::Boolean.new.cast(params[:include_raw_metrics])
          ).as_json
        end
      end
    end
  end
end
