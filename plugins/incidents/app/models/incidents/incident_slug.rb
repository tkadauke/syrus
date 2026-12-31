module Incidents
  class IncidentSlug < Syrus::Host::Record
    self.table_name = "incident_slugs"
    after_commit { SearchIndex.refresh(incident_id) }
    belongs_to :incident
    attr_readonly :incident_id, :slug
  end
end
