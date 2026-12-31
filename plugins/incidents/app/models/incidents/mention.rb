module Incidents
  class Mention < Syrus::Host::Record
    self.table_name = "incident_mentions"
    belongs_to :timeline_entry
  end
end
