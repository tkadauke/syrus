module Monitors
  # Starts the investigation of a newly opened incident whose monitor is set to
  # investigate, off the request that opened it.
  class StartInvestigationJob < Syrus::Host::BackgroundJob
    queue_as :control_plane

    def perform(incident_id)
      incident = Incident.find_by(id: incident_id)
      return unless incident&.open?

      Investigations::Starter.new.call(incident, started_by: "policy")
    end
  end
end
