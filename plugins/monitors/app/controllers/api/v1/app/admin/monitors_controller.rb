module Api
  module V1
    module App
      module Admin
        # The monitors list and the in-flight view. Monitors are instance
        # configuration, so every endpoint is for administrators.
        class MonitorsController < Syrus::Host::AppAdminController
          before_action :require_monitors_enabled

          def index
            filter = ::Monitors::Filter.from_params(params, user: Syrus::Host::Current.user)
            monitors = ::Monitors::MonitorList.new(scope: filter.apply(::Monitors::Monitor.all)).call
            render json: {
              monitors: monitors,
              total: ::Monitors::Monitor.count,
              filter: filter.to_h,
              filter_schema: ::Monitors::Filter.schema(user: Syrus::Host::Current.user),
              in_flight_count: in_flight_runs.size
            }
          end

          def in_flight
            render json: { runs: in_flight_runs.map { |run| ::Monitors::RunSummary.call(run) }, server_time: Time.current.iso8601 }
          end

          private

          def in_flight_runs
            @in_flight_runs ||= ::Monitors::Run.history.in_flight.includes(:monitor_version, :step_results, monitor: :target).order(:queued_at, :id).to_a
          end

          def require_monitors_enabled
            return if ::Monitors.enabled?

            render_error("not_found", I18n.t("monitors.api.plugin_disabled"), status: :not_found)
          end
        end
      end
    end
  end
end
