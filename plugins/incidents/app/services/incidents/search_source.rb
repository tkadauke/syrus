module Incidents
  class SearchSource
    def self.search_tables = { SearchIndex.table_name => SearchIndex::TABLE_SQL }
    def self.search_database_tables = search_tables.keys
    def self.search_database_rebuild_key = "incidents"
    def self.search_database_content_version = "2"
    def self.current_content_version = Syrus::Host::SearchIndexVersion.current(search_database_rebuild_key)
    def self.search_database_rebuild_units = Incident.count
    def self.finish_content_version! = Syrus::Host::SearchIndexVersion.write!(search_database_rebuild_key, search_database_content_version)
    def self.search_database_integrity_repair_needed? = SearchIndex.count != Incident.count
    def self.backfill_search_table(_name) = SearchIndex.rebuild!
    def self.rebuild_search_table(name) = backfill_search_table(name)

    def self.search_database_rebuild_batch(task:, reason:)
      cursor = task.checkpoint["last_incident_id"]
      SearchIndex.connection.execute("DELETE FROM incident_fts") unless cursor
      ids = Incident.where("id > ?", cursor.to_i).order(:id).limit(Syrus::Host::SearchIndexWriteLimits.clamp_rows(task.batch_size)).ids
      SearchIndex.replace(ids) if ids.any?
      task.checkpoint_will_change!
      task.checkpoint["last_incident_id"] = ids.last if ids.any?
      if ids.empty? || ids.last >= Incident.maximum(:id).to_i
        finish_content_version!
        task.checkpoint["incidents_done"] = true
      end
      Syrus::Host::MaintenanceTaskResult.new(done: false, processed: ids.size.nonzero? || 1, failed: 0,
        message: I18n.t("incidents.indexed", count: ids.size), level: "progress")
    end

    def self.search_type = "incident"
    def self.search_type_label = I18n.t("incidents.title")
    def self.filter_subject = :incident
    def self.row_id_key = :incident_id

    def self.search_rows(query:, user:, limit:)
      SearchIndex.search(query, user: user, limit: limit)
    end

    def self.filtered_search_rows(query:, user:, limit:, tree:)
      scope = filtered_scope(tree: tree, user: user)
      SearchIndex.search(query, user: user, limit: limit, scope: scope)
    end

    def self.filtered_scope(tree:, user:, ids: nil)
      return Incident.none unless Incidents.enabled? && user

      scope = Policy.new(user).scope
      scope = scope.where(id: ids) if ids
      SearchFilter.new(tree, user: user).apply(scope)
    end

    def self.result_json(row:, user:)
      results_by_id(rows: [ row ], user: user)[row.fetch(:incident_id)]
    end

    def self.results_by_id(rows:, user:)
      matches = SearchIndex.read(rows, user: user)
      return {} if matches.empty?

      latest = DecisionEvent.latest_transitions(matches.map { |record, _| record.id })
      matches.to_h do |record, match|
        state = record.state_after(latest[record.id]&.decision_request)
        result = { type: search_type, id: record.id, slug: record.display_id, title: SharedText.redact(record.title),
          snippet: match[:snippet], rank: match[:rank], path: match[:path], state: state,
          created_at: record.created_at.iso8601, updated_at: record.updated_at.iso8601 }
        [ record.id, result ]
      end
    end
  end
end
