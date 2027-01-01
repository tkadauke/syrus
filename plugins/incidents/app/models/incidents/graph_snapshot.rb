module Incidents
  class GraphSnapshot < ImmutableRecord
    self.table_name = "incident_graph_snapshots"
    belongs_to :timeline_entry

    # References always point directly at a data-bearing version of this graph.
    def series
      snapshot.fetch("series") do
        self.class.find_by!(timeline_entry_id:, version: snapshot.fetch("series_version")).snapshot.fetch("series")
      end
    end

    def projection
      SharedText.fields(snapshot.except("series_version")).merge(
        "series" => series.map { |line| SharedText.fields(line) },
        "id" => timeline_entry_id, "version" => version, "created_at" => created_at
      )
    end
  end
end
