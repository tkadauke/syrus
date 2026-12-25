module Api
  module V1
    module App
      module Monitors
        class MonitorIncidentsController < Syrus::Host::AppController
          before_action :require_monitors_enabled
          rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", I18n.t("monitors.api.not_found"), status: :not_found) }

          def index
            render json: ::Monitors::IncidentList.new.call
          end

          def acknowledge
            incident = ::Monitors::Incident.find_by(id: params[:id], monitor_id: params[:monitor_id])
            return refuse(::Monitors::Refusal.new(:incident_unknown), status: :not_found) unless incident

            result = rules.acknowledge_incident(incident, reason: body["reason"], actor: actor)
            return refuse(result.refusals) unless result.ok?

            render json: { incident: ::Monitors::MonitorIncidents.entry(result.value) }
          end

          private

          def rules = @rules ||= ::Monitors::RuleService.new
          def actor = Syrus::Host::Current.user
          def body = request.request_parameters

          def refuse(refusals, status: :unprocessable_content)
            refusals = Array(refusals)
            payload = refusals.map { |refusal| refusal.to_h.merge(message: refusal.message) }
            render json: { error: { code: refusals.first.code.to_s, message: refusals.first.message, issues: payload } }, status: status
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
