module Api
  module V1
    module App
      # The monitors views: the list, the runs executing now and the run
      # inspector. Monitors are instance-wide, so every signed-in user may
      # read them; starting a run again needs an admin.
      class MonitorsController < Syrus::Host::AppController
        include Syrus::Host::Paginatable

        PER_PAGE = 25

        before_action :require_plugin_enabled

        def index
          relation = filter.apply(::Monitors::Monitor.includes(:target, :current_version)).order(:name, :id)
          total = relation.count
          page = page_param
          per_page = per_page_param
          monitors = relation.offset((page - 1) * per_page).limit(per_page).to_a
          statuses = ::Monitors::MonitorStatus.for(monitors)
          render json: {
            monitors: monitors.map { |monitor| ::Monitors::ListPayload.row(monitor, statuses.fetch(monitor.id)) },
            filter: filter.to_h,
            filter_schema: ::Monitors::Filter.schema(user: Syrus::Host::Current.user),
            states: ::Monitors::MonitorStatus::STATES,
            pagination: { page: page, per_page: per_page, total: total, total_pages: (total.to_f / per_page).ceil }
          }
        end

        def in_flight
          runs = ::Monitors::Run.in_flight.includes(:monitor, :monitor_version, :target, :step_results).order(:id).to_a
          render json: { runs: runs.map { |run| ::Monitors::RunPayload.in_flight(run) }, server_time: Time.current.iso8601 }
        end

        def show_run
          run = find_run
          return unless run

          render json: { run: ::Monitors::RunPayload.detail(run) }
        end

        def run_again
          return render_error("forbidden", t_api(:admin_required), status: :forbidden) unless Syrus::Host::Current.user.admin?

          run = find_run
          return unless run
          return render_error("run_not_repeatable", t_api(:run_not_repeatable), status: :unprocessable_content) unless run.monitor

          result = ::Monitors::RunLauncher.new.call(run.monitor, trigger: "manual")
          if result.ok?
            render json: { run: ::Monitors::RunPayload.in_flight(result.value.run) }, status: :created
          else
            refusal = result.refusals.first
            render json: { error: { code: refusal.code, message: refusal.message, fields: refusal.fields } }, status: :unprocessable_content
          end
        end

        def artifact_content
          artifact = ::Monitors::Artifact.find_by(id: params[:id])
          kind = artifact && ::Monitors::ArtifactKinds.fetch(artifact.kind)
          return render_error("not_found", t_api(:not_found), status: :not_found) unless kind&.binary

          response.headers["X-Content-Type-Options"] = "nosniff"
          send_data artifact.payload_blob, type: inline_image_type(artifact.content_type), disposition: "inline"
        end

        private

        INLINE_IMAGE_TYPES = %w[image/png image/jpeg image/webp].freeze

        def inline_image_type(content_type)
          INLINE_IMAGE_TYPES.include?(content_type) ? content_type : "application/octet-stream"
        end

        def filter
          @filter ||= ::Monitors::Filter.from_params(params, user: Syrus::Host::Current.user)
        end

        def find_run
          run = ::Monitors::Run.includes(:monitor, :monitor_version, :target).find_by(id: params[:id])
          render_error("not_found", t_api(:not_found), status: :not_found) unless run
          run
        end

        def require_plugin_enabled
          render_error("plugin_disabled", t_api(:plugin_disabled), status: :not_found) unless ::Monitors.enabled?
        end

        def t_api(key) = I18n.t("monitors.api.#{key}")
      end
    end
  end
end
