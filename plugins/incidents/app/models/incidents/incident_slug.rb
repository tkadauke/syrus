module Incidents
  class IncidentSlug < Syrus::Host::Record
    self.table_name = "incident_slugs"
    belongs_to :incident
    attr_readonly :incident_id, :slug
  end
end
