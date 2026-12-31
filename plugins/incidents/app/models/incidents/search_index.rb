module Incidents
  class SearchIndex < Syrus::Host::SearchRecord
    self.table_name = "incident_fts"
    include Syrus::Host::FtsQueryParser

    TABLE_SQL = <<~SQL.freeze
      CREATE VIRTUAL TABLE IF NOT EXISTS incident_fts USING fts5(
        body,
        tokenize = 'porter unicode61'
      )
    SQL

    class << self
      def refresh(id)
        return unless id
        unless Incidents.enabled?
          connection.execute("DELETE FROM incident_fts WHERE rowid = #{id.to_i}") if Syrus::Host::SearchDatabaseTasks.table_exists?(table_name)
          return
        end

        prepare!
        replace([ id ])
      end

      def rebuild!
        return unless Incidents.enabled?

        connection.execute(TABLE_SQL)
        connection.execute("DELETE FROM incident_fts")
        Incident.in_batches(of: 100) { |batch| replace(batch.ids) }
        SearchSource.finish_content_version!
      end

      def replace(ids)
        # Serialize writers before reading the primary, so a slow backfill
        # cannot overwrite a concurrent redaction with an older snapshot.
        connection.transaction do
          connection.execute("DELETE FROM incident_fts WHERE rowid IN (#{ids.map(&:to_i).join(',')})")
          Incident.uncached do
            SearchDocument.build(Incident.where(id: ids)).each do |id, doc|
              connection.exec_insert("INSERT INTO incident_fts(rowid, body) VALUES (?, ?)", "Index incident", [ bind(id), bind(doc.body) ])
            end
          end
        end
      end

      def search(query, user:, limit: 20, scope: nil)
        query = query.to_s.delete("\x00").strip
        return [] unless Incidents.enabled? && user && query.present? && query.size <= 512

        prepare!
        visible = visible_scope(user, scope)
        exact = /\Ainc-(\d{1,18})\z/i.match(query)
        visible = visible.where(id: exact[1]) if exact
        expression = parse_fts_query(query)
        matches = []
        # Fetch unranked candidate IDs only. No corpus-wide BM25 statistics,
        # excerpts or result limits can reveal another repository's matches.
        each_candidate_batch(expression) do |ids|
          docs = SearchDocument.build(visible.where(id: ids))
          next if docs.empty?

          rows = connection.exec_query(<<~SQL, "Highlight visible incidents", [ bind(expression) ]).rows
            SELECT rowid, highlight(incident_fts, 0, char(1), char(2))
            FROM incident_fts WHERE rowid IN (#{docs.keys.join(',')}) AND incident_fts MATCH ?
          SQL
          rows.each { |id, text| matches << docs.fetch(id).match(text, query) }
        end
        matches.compact!
        matches.sort_by! { |row| [ row[:priority], row[:rank], -row[:incident_id] ] }
        limit ? matches.first(limit) : matches
      end

      def read(rows, user:, scope: nil)
        return [] unless Incidents.enabled? && user && rows.any?

        Incident.uncached do
          records = visible_scope(user, scope).where(id: rows.pluck(:incident_id))
          docs = SearchDocument.build(records)
          rows.filter_map do |row|
            doc = docs[row[:incident_id]]
            next unless doc && doc.revision == row[:revision]

            suffix = row[:suffix].presence || ("?source=1" if doc.record.merged_into_id)
            [ doc.record, row.merge(path: "#{doc.record.web_path}#{suffix}") ]
          end
        end
      end

      private

      def visible_scope(user, scope)
        visible = Policy.new(user).scope
        scope ? visible.where(id: scope.select(:id)) : visible
      end

      def each_candidate_batch(expression)
        cursor = 0
        loop do
          ids = connection.select_values(<<~SQL, "Incident candidates", [ bind(expression), bind(cursor) ])
            SELECT rowid FROM incident_fts WHERE incident_fts MATCH ? AND rowid > ? ORDER BY rowid LIMIT 100
          SQL
          break if ids.empty?

          yield ids
          cursor = ids.last
        end
      end

      # Global Search may never be installed. Also backfill when upgrading
      # an instance that already had Incidents enabled.
      def prepare!
        return if Syrus::Host::SearchDatabaseTasks.table_exists?(table_name) &&
          SearchSource.current_content_version == SearchSource.search_database_content_version

        rebuild!
      end
    end
  end
end
