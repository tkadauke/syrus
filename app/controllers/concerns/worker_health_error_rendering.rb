module WorkerHealthErrorRendering
  extend ActiveSupport::Concern

  included do
    rescue_from ArgumentError do |error|
      render_error("worker_health_range_invalid", error.message, status: :bad_request)
    end
  end
end
