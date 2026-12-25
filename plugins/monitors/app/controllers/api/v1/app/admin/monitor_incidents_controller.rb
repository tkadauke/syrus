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

          # Starts the incident's investigation; the operations behind the
          # `monitor_investigate` tool are the same.
          def investigate
            incident = find_incident
            return refuse(::Monitors::Refusal.new(:incident_unknown), status: :not_found) unless incident

            result = ::Monitors::Operations::Investigate.new({ "incident_id" => incident.id }, actor: actor).execute
            return refuse(result.refusals) unless result.ok?

            render json: { incident: ::Monitors::MonitorIncidents.entry(incident.reload) }
          end

          def accept_investigation
            decide { |investigation| decision.accept(investigation, actor: actor) }
          end

          def reject_investigation
            decide { |investigation| decision.reject(investigation, actor: actor, reason: body["reason"]) }
          end

          private

          def find_incident = ::Monitors::Incident.find_by(id: params[:id], monitor_id: params[:monitor_id])

          def decision = ::Monitors::Investigations::Decision.new(rules: rules)

          def decide
            incident = find_incident
            return refuse(::Monitors::Refusal.new(:incident_unknown), status: :not_found) unless incident

            investigation = incident.investigation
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
