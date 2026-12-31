module Incidents
  class SearchSource
    def self.search_tables = { SearchIndex.table_name => SearchIndex::TABLE_SQL }
    def self.search_database_tables = search_tables.keys
    def self.search_database_rebuild_key = "incidents"
    def self.search_database_content_version = "1"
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

    def self.filtered_scope(ids:, tree:, user:)
      return Incident.none unless Incidents.enabled? && user

      SearchFilter.new(tree, user: user).apply(Policy.new(user).scope.where(id: ids))
    end

    def self.result_json(row:, user:)
      record, match = SearchIndex.read([ row ], user: user).first
      return unless record

      { type: search_type, id: record.id, slug: record.display_id, title: SharedText.redact(record.title),
        snippet: match[:snippet], rank: match[:rank], path: match[:path], state: record.decision_state,
        created_at: record.created_at.iso8601, updated_at: record.updated_at.iso8601 }
    end
  end
end
