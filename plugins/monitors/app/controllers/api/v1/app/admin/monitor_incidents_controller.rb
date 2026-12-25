module Api
  module V1
    module App
      module Admin
        # The incidents page, and acknowledging an incident of a monitor (one
        # rule-service call).
        class MonitorIncidentsController < MonitorsApiController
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
        end
      end
    end
  end
end
