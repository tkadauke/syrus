module Monitors
  # The incidents page: every open incident, acknowledged or not, and the most
  # recent closed ones, across all monitors. Each links to its runs. Every
  # field is a stored value; the status is derived from the incident's state
  # and whether it was acknowledged, never from a message.
  class IncidentList
    CLOSED_LIMIT = 50

    def call
      open = Incident.opened.includes(:investigation, monitor: :target).order(opened_at: :desc, id: :desc).to_a
      closed = Incident.closed.includes(:investigation, monitor: :target).order(closed_at: :desc, id: :desc).limit(CLOSED_LIMIT).to_a
      {
        open: open.reject(&:acknowledged?).map { |incident| entry(incident) },
        acknowledged: open.select(&:acknowledged?).map { |incident| entry(incident) },
        closed: closed.map { |incident| entry(incident) },
        closed_limit: CLOSED_LIMIT
      }
    end

    def self.status(incident)
      return "closed" if incident.closed?

      incident.acknowledged? ? "acknowledged" : "open"
    end

    private

    def entry(incident)
      MonitorIncidents.entry(incident).merge(
        status: self.class.status(incident),
        monitor: { id: incident.monitor_id, name: incident.monitor.name }
      )
    end
  end
end
