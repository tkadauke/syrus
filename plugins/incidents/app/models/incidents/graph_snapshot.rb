module Incidents
  class GraphSnapshot < ImmutableRecord
    self.table_name = "incident_graph_snapshots"
    belongs_to :timeline_entry

    def projection
      SharedText.fields(snapshot).merge(
        "series" => snapshot.fetch("series").map { |line| SharedText.fields(line) },
        "id" => timeline_entry_id, "version" => version, "created_at" => created_at
      )
    end
  end
end
