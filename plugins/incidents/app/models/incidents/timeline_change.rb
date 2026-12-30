module Incidents
  class TimelineChange < ImmutableRecord
    self.table_name = "incident_timeline_changes"
    belongs_to :timeline_entry
  end
end
