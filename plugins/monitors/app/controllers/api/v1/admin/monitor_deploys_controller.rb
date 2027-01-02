module Api
  module V1
    module Admin
      # Operator API for a deploy pipeline: announces that a target was
      # deployed at a revision.
      #
      #   POST /api/v1/admin/monitors/targets/:id/deploys   {"revision": "<revision>"}
      #
      # It is authenticated with an administrator's API token like the rest of
      # /api/v1/admin. It records the same deploy event the scheduler records
      # when it reads a changed revision, and starts the target's after-deploy
      # monitors. Announcing the revision the target is already at records
      # nothing.
      class MonitorDeploysController < Syrus::Host::AdminController
        before_action :require_monitors_enabled
        include ::Monitors::ActionGuard
        rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", I18n.t("monitors.api.not_found"), status: :not_found) }

        def create
          target = ::Monitors::Target.find(params[:id])
          revision = request.request_parameters["revision"]
          return refuse(::Monitors::Refusal.new(:revision_invalid, reason: "not_a_string")) unless revision.is_a?(String) || revision.is_a?(Integer)

          result = ::Monitors::DeployTracker.new.call(target, revision, source: "announced")
          return refuse(result.refusals) unless result.ok?

          observation = result.value
          render json: {
            recorded: !observation.event.nil?,
            deploy: observation.event&.to_entry,
            runs: observation.launches.map { |launch| { run_id: launch.run&.id, skipped: launch.skipped } }
          }, status: observation.event ? :created : :ok
        end

        private

        def action_user = current_api_user

        def refuse(refusals)
          refusals = Array(refusals)
          issues = refusals.map { |refusal| refusal.to_h.merge(message: refusal.message) }
          render json: { error: { code: refusals.first.code.to_s, message: refusals.first.message, issues: issues } }, status: :unprocessable_content
        end

        def require_monitors_enabled
          return if ::Monitors.enabled?

          render_error("not_found", I18n.t("monitors.api.plugin_disabled"), status: :not_found)
        end
      end
    end
  end
end
