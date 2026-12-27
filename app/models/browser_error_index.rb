class BrowserErrorIndex < SearchRecord
  include FtsQueryParser

  MAX_LIMIT = 500

  class << self
    def upsert(event)
      fields = index_fields(event)
      connection.transaction do
        delete(event.id)
        connection.exec_insert(
          <<~SQL.squish,
            INSERT INTO browser_error_fts (
              message,
              search_text,
              browser_error_event_id,
              occurred_at,
              app_revision,
              fingerprint,
              name,
              path,
              user_id
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
          "BrowserErrorIndex Upsert",
          [
            bind(fields.fetch(:message)),
            bind(fields.fetch(:search_text)),
            bind(event.id),
            bind(event.occurred_at&.iso8601(6)),
            bind(event.app_revision),
            bind(event.fingerprint),
            bind(event.name),
            bind(event.path),
            bind(event.user_id)
          ]
        )
      end
    end

    def delete(event_id)
      connection.exec_delete(
        "DELETE FROM browser_error_fts WHERE browser_error_event_id = ?",
        "BrowserErrorIndex Delete",
        [ bind(event_id) ]
      )
    end

    def prune_before(cutoff, limit:)
      return unless available?

      connection.exec_delete(
        <<~SQL.squish,
          DELETE FROM browser_error_fts
          WHERE rowid IN (
            SELECT rowid
            FROM browser_error_fts
            WHERE occurred_at < ?
            ORDER BY occurred_at ASC, rowid ASC
            LIMIT ?
          )
        SQL
        "BrowserErrorIndex Prune",
        [ bind(cutoff.iso8601(6)), bind(limit) ]
      )
    end

    def search(query:, since:, until_time: nil, app_revision: nil, limit: 100)
      return [] unless available?

      binds = []
      wheres = [ "occurred_at >= ?" ]
      binds << bind(since.iso8601(6))

      if until_time.present?
        wheres << "occurred_at <= ?"
        binds << bind(until_time.iso8601(6))
      end
      if app_revision.present?
        wheres << "app_revision = ?"
        binds << bind(app_revision)
      end
      if query.present?
        wheres << "browser_error_fts MATCH ?"
        binds << bind(parse_fts_query(query))
      end

      binds << bind([[limit.to_i, 1].max, MAX_LIMIT].min)
      connection.exec_query(
        <<~SQL.squish,
          SELECT browser_error_event_id
          FROM browser_error_fts
          WHERE #{wheres.join(" AND ")}
          ORDER BY occurred_at DESC, browser_error_event_id DESC
          LIMIT ?
        SQL
        "BrowserErrorIndex Search",
        binds
      ).map { |row| row["browser_error_event_id"] }
    rescue ActiveRecord::StatementInvalid, SQLite3::SQLException
      []
    end

    # Table existence only changes via syrus:prepare_search (a separate
    # boot-time process, or an explicit reset in this process's tests/console),
    # so memoize it instead of round-tripping to sqlite_master on every search.
    def available?
      return @available if defined?(@available)

      @available = connection.select_value("SELECT name FROM sqlite_master WHERE name = 'browser_error_fts'").present?
    rescue ActiveRecord::StatementInvalid, SQLite3::SQLException
      false
    end

    def reset_availability_cache!
      remove_instance_variable(:@available) if defined?(@available)
    end

    def rebuild!
      BrowserErrorEvent.where(occurred_at: BrowserErrorEvent::RETENTION.ago..).find_each do |event|
        upsert(event)
      end
    end

    def search_values(event)
      [
        event.name,
        event.path,
        event.url,
        event.fingerprint,
        event.stack,
        event.component_stack,
        event.user_agent,
        event.route_params,
        event.feature_flags,
        event.recent_api_requests,
        event.recent_errors,
        event.metadata
      ]
    end

    def index_fields(event)
      message = SearchIndexWriteLimits.prefix(
        event.message,
        index: "browser_error",
        record_id: event.id,
        field: :message
      )
      remaining = SearchIndexWriteLimits::MAX_ROW_BYTES - message.bytesize
      search_text = SearchIndexWriteLimits.join_prefix(
        search_values(event),
        limit: remaining,
        index: "browser_error",
        record_id: event.id,
        field: :search_text
      )
      { message: message, search_text: search_text }
    end
  end
end
