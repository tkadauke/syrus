module Api
  module V1
    module App
      module Admin
        # Acknowledging an incident of a monitor from the admin monitor page
        # (one rule-service call). The incidents list is served by the non-admin
        # controller at /api/v1/app/monitors/incidents.
        class MonitorIncidentsController < MonitorsApiController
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
