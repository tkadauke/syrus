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

          # Starts the incident's one investigation by hand (the same Starter
          # the alert policy uses).
          def investigate
            incident = find_incident
            return refuse(::Monitors::Refusal.new(:incident_unknown), status: :not_found) unless incident

            started = ::Monitors::Investigations::Starter.new.start(incident, started_by: "operator")
            return refuse(started.refusals) unless started.ok?

            render json: { incident: ::Monitors::MonitorIncidents.entry(incident.reload) }, status: :created
          end

          # Accepts the investigation's one proposed fix.
          def accept_proposal
            decide { |investigation| ::Monitors::Investigations::Decision.new.accept(investigation, actor: actor) }
          end

          def reject_proposal
            decide { |investigation| ::Monitors::Investigations::Decision.new.reject(investigation, actor: actor) }
          end

          private

          def find_incident = ::Monitors::Incident.find_by(id: params[:id], monitor_id: params[:monitor_id])

          def decide
            incident = find_incident
            investigation = incident&.investigation
            return refuse(::Monitors::Refusal.new(:investigation_unknown), status: :not_found) unless investigation

            result = yield investigation
            return refuse(result.refusals) unless result.ok?

            render json: { incident: ::Monitors::MonitorIncidents.entry(incident.reload) }
          end
        end
      end
    end
  end
end
