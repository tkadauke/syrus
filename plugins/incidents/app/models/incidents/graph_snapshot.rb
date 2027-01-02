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

    def self.projections(heads)
      keys = heads.filter_map do |head|
        [ head.timeline_entry_id, head.snapshot["series_version"] ] if head.snapshot["series_version"]
      end
      return heads.map(&:projection) if keys.empty?

      sources = where([ :timeline_entry_id, :version ] => keys).index_by { |row| [ row.timeline_entry_id, row.version ] }
      heads.map do |head|
        lines = head.snapshot.fetch("series") do
          sources.fetch([ head.timeline_entry_id, head.snapshot.fetch("series_version") ]).snapshot.fetch("series")
        end
        head.projection(lines: lines)
      end
    end

    def projection(lines: series)
      SharedText.fields(snapshot.except("series_version")).merge(
        "markers" => snapshot.fetch("markers", []).map { |marker| SharedText.fields(marker) },
        "series" => lines.map { |line| SharedText.fields(line) },
        "id" => timeline_entry_id, "version" => version, "created_at" => created_at
      )
    end
  end
end
