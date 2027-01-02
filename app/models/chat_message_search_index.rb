require "set"

class ChatMessageSearchIndex < SearchRecord
  include FtsQueryParser

  INDEXED_MESSAGE_KEY_PREFIX = "indexed_chat_message:".freeze
  CONTENT_VERSION_KEY = "chat_message_content_version".freeze
  CONTENT_VERSION = "2".freeze
  CONTENT_VERSION_REINDEXING = "#{CONTENT_VERSION}:reindexing".freeze
  BACKFILL_CURSOR_KEY = "last_backfilled_id".freeze

  class << self
    def insert(message)
      return unless indexable?(message)
      return if indexed?(message.id)

      # A chat deleted (or soft-deleted) mid-flight must not repopulate the
      # index after ChatSessionCleanupJob purged its rows: re-fetch the
      # ChatSession from the primary DB (never a possibly-stale cached
      # association) right before inserting, and skip when it is gone or
      # soft-deleted.
      chat_session = ChatSession.active.find_by(id: message.chat_session_id)
      return unless chat_session

      connection.transaction { write_messages!(chat_session.user_id, [ message ]) }
    end

    # Keep the same primary -> search lock order as archive cleanup. Release
    # the session between batches so a new archive can interrupt a long rebuild.
    def restore_session!(id)
      cursor = 0
      loop do
        cursor = ChatSession.transaction do
          chat = ChatSession.active.lock.find_by(id:)
          next unless chat

          # At most 600 bind parameters per FTS insert, below SQLite's legacy limit.
          messages = chat.messages.active.where(role: %w[user assistant]).where("id > ?", cursor)
            .reorder(:id).limit(100).to_a
          next if messages.empty?

          connection.transaction do
            keys = messages.map { |message| bind(indexed_message_key(message.id)) }
            indexed = connection.select_values(
              "SELECT key FROM chat_search_metadata WHERE key IN (#{([ '?' ] * keys.size).join(', ')})",
              "ChatMessageSearchIndex Batch Markers", keys
            ).to_set
            missing = messages.select { |message| !indexed.include?(indexed_message_key(message.id)) && indexable?(message) }
            write_messages!(chat.user_id, missing) if missing.any?
          end
          messages.last.id
        end
        break unless cursor
      end
    end

    def search(
      query,
      chat_session_id: nil,
      chat_session_ids: nil,
      limit: 20,
      snippet_start: "<mark>",
      snippet_end: "</mark>",
      snippet_tokens: 24
    )
      scoped_chat_session_ids = Array(chat_session_ids)
      scoped_chat_session_ids << chat_session_id if chat_session_id.present?
      scoped_chat_session_ids = scoped_chat_session_ids.compact_blank.uniq
      return [] if scoped_chat_session_ids.empty?

      predicates = [ "chat_message_fts MATCH ?" ]
      binds = [
        bind(snippet_start.to_s),
        bind(snippet_end.to_s),
        bind(snippet_tokens.to_i),
        bind(parse_fts_query(query))
      ]

      predicates << "chat_session_id IN (#{([ '?' ] * scoped_chat_session_ids.size).join(', ')})"
      binds.concat(scoped_chat_session_ids.map { |id| bind(id) })

      limit_sql = ""
      if limit.present?
        limit_sql = "LIMIT ?"
        binds << bind(limit.to_i)
      end

      rows = connection.exec_query(
        <<~SQL.squish,
          SELECT
            chat_message_id,
            chat_session_id,
            user_id,
            role,
            created_at,
            snippet(chat_message_fts, 0, ?, ?, '...', ?) AS snippet,
            bm25(chat_message_fts) AS rank
          FROM chat_message_fts
          WHERE #{predicates.join(" AND ")}
          ORDER BY rank ASC, created_at DESC, chat_message_id DESC
          #{limit_sql}
        SQL
        "ChatMessageSearchIndex Search",
        binds
      )

      rows.map(&:symbolize_keys)
    end

    # Global search authorizes these candidates against the primary database
    # before returning them. Paging candidates avoids materializing every chat
    # session id, which cannot be expressed as a cross-database subquery because
    # the FTS index intentionally uses the separate search database.
    def search_candidates(query, limit:, offset: 0)
      rows = connection.exec_query(
        <<~SQL.squish,
          SELECT
            chat_message_id,
            chat_session_id,
            user_id,
            role,
            created_at,
            snippet(chat_message_fts, 0, ?, ?, '...', ?) AS snippet,
            bm25(chat_message_fts) AS rank
          FROM chat_message_fts
          WHERE chat_message_fts MATCH ?
          ORDER BY rank ASC, created_at DESC, chat_message_id DESC
          LIMIT ? OFFSET ?
        SQL
        "ChatMessageSearchIndex Candidate Search",
        [
          bind("<mark>"),
          bind("</mark>"),
          bind(24),
          bind(parse_fts_query(query)),
          bind(limit.to_i),
          bind(offset.to_i)
        ]
      )

      rows.map(&:symbolize_keys)
    end

    def matching_chat_session_page(query, chat_session_ids:, limit:, offset:)
      rows = chat_session_id_batches(chat_session_ids).flat_map do |scoped_chat_session_ids|
        next [] if scoped_chat_session_ids.empty?

        session_predicate = "chat_session_id IN (#{([ '?' ] * scoped_chat_session_ids.size).join(', ')})"
        connection.exec_query(
          <<~SQL.squish,
            WITH matches AS (
              SELECT
                chat_session_id,
                chat_message_id,
                created_at,
                bm25(chat_message_fts) AS rank
              FROM chat_message_fts
              WHERE chat_message_fts MATCH ? AND #{session_predicate}
            ), ranked_matches AS (
              SELECT
                *,
                ROW_NUMBER() OVER (
                  PARTITION BY chat_session_id
                  ORDER BY rank ASC, created_at DESC, chat_message_id DESC
                ) AS match_number
              FROM matches
            )
            SELECT chat_session_id, rank, created_at, chat_message_id
            FROM ranked_matches
            WHERE match_number = 1
          SQL
          "ChatMessageSearchIndex Matching Session Batch",
          [ bind(parse_fts_query(query)), *scoped_chat_session_ids.map { |id| bind(id) } ]
        ).to_a
      end
      rows.sort! do |left, right|
        (left.fetch("rank").to_f <=> right.fetch("rank").to_f).nonzero? ||
          (right.fetch("created_at").to_s <=> left.fetch("created_at").to_s).nonzero? ||
          right.fetch("chat_message_id").to_i <=> left.fetch("chat_message_id").to_i
      end
      page = rows.slice(offset.to_i, limit.to_i) || []

      { chat_session_ids: page.map { |row| row.fetch("chat_session_id").to_i }, total: rows.size }
    end

    def top_matches_by_chat_session(
      query,
      chat_session_ids:,
      matches_per_session:,
      snippet_start: "<mark>",
      snippet_end: "</mark>",
      snippet_tokens: 24
    )
      scoped_chat_session_ids = Array(chat_session_ids).compact_blank.uniq
      return [] if scoped_chat_session_ids.empty?

      session_predicate = "chat_session_id IN (#{([ '?' ] * scoped_chat_session_ids.size).join(', ')})"
      rows = connection.exec_query(
        <<~SQL.squish,
          WITH matches AS (
            SELECT
              chat_message_id,
              chat_session_id,
              user_id,
              role,
              created_at,
              snippet(chat_message_fts, 0, ?, ?, '...', ?) AS snippet,
              bm25(chat_message_fts) AS rank
            FROM chat_message_fts
            WHERE chat_message_fts MATCH ? AND #{session_predicate}
          ), ranked_matches AS (
            SELECT
              *,
              ROW_NUMBER() OVER (
                PARTITION BY chat_session_id
                ORDER BY rank ASC, created_at DESC, chat_message_id DESC
              ) AS match_number,
              COUNT(*) OVER (PARTITION BY chat_session_id) AS match_count
            FROM matches
          )
          SELECT *
          FROM ranked_matches
          WHERE match_number <= ?
          ORDER BY rank ASC, created_at DESC, chat_message_id DESC
        SQL
        "ChatMessageSearchIndex Top Matches By Session",
        [
          bind(snippet_start.to_s),
          bind(snippet_end.to_s),
          bind(snippet_tokens.to_i),
          bind(parse_fts_query(query)),
          *scoped_chat_session_ids.map { |id| bind(id) },
          bind(matches_per_session.to_i)
        ]
      )

      rows.map(&:symbolize_keys)
    end

    # The authorization scope lives in the primary database while the FTS
    # index is a separate SQLite database, including in MySQL production.
    # Accept the relation at this boundary so callers do not eagerly allocate
    # full ChatSession records; only its id projection crosses databases.
    def chat_session_id_batches(value)
      if value.is_a?(ActiveRecord::Relation)
        Enumerator.new do |batches|
          value.in_batches(of: 500) { |batch| batches << batch.pluck(:id).map(&:to_i) }
        end
      else
        Array(value).compact_blank.map(&:to_i).uniq.each_slice(500)
      end
    end

    def indexed?(message_id)
      connection.select_value(
        "SELECT 1 FROM chat_search_metadata WHERE key = ? LIMIT 1",
        "ChatMessageSearchIndex Indexed",
        [ bind(indexed_message_key(message_id)) ]
      ).present?
    end

    # Hard-deletes every FTS row (and its indexed-marker metadata) for a
    # chat session. Used when a ChatSession is destroyed so the search
    # index does not accumulate orphaned rows. No-ops when the search
    # schema has not been created (fresh installs, minimal test setups).
    def delete_for_chat_session(chat_session_id)
      return unless SyrusSearchDatabaseTasks.table_exists?("chat_message_fts")

      connection.transaction do
        message_ids = connection.select_values(
          "SELECT chat_message_id FROM chat_message_fts WHERE chat_session_id = ?",
          "ChatMessageSearchIndex Session Message Ids",
          [ bind(chat_session_id) ]
        )

        connection.exec_delete(
          "DELETE FROM chat_message_fts WHERE chat_session_id = ?",
          "ChatMessageSearchIndex Delete Session Rows",
          [ bind(chat_session_id) ]
        )

        message_ids.each do |message_id|
          connection.exec_delete(
            "DELETE FROM chat_search_metadata WHERE key = ?",
            "ChatMessageSearchIndex Delete Indexed Marker",
            [ bind(indexed_message_key(message_id)) ]
          )
        end
      end
    end

    def indexable?(message)
      message.deleted_at.nil? && message.role.in?(%w[user assistant]) && message.content.present? && content_for(message).present?
    end

    # This is the canonical database-side definition of a message that may
    # receive a search row. Use a SQL join rather than the chat_session
    # association so callers never make eligibility decisions from a stale
    # loaded association.
    def search_eligible_scope
      ChatMessage.active
        .joins(:chat_session)
        .merge(ChatSession.active)
        .where(role: %w[user assistant])
        .where.not(content: [ nil, "" ])
    end

    def content_version_current?
      current_content_version == CONTENT_VERSION
    end

    def search_database_rebuild_key = "chats"
    def search_database_content_version = CONTENT_VERSION
    def current_content_version
      return nil unless SyrusSearchDatabaseTasks.table_exists?("chat_search_metadata")

      metadata_value(CONTENT_VERSION_KEY)
    end
    def search_database_tables = %w[chat_message_fts chat_search_metadata]
    def search_database_rebuild_units = search_eligible_scope.count

    def search_database_integrity_repair_needed?
      return search_database_rebuild_units.positive? unless SyrusSearchDatabaseTasks.table_exists?("chat_search_metadata")

      indexed = connection.select_values("SELECT key FROM chat_search_metadata WHERE key LIKE 'indexed_chat_message:%'").map { |key| key.delete_prefix(INDEXED_MESSAGE_KEY_PREFIX).to_i }.to_set
      search_eligible_scope.find_each.any? { |message| indexable?(message) && !indexed.include?(message.id) }
    end

    def search_database_rebuild_batch(task:, reason:)
      task.current_step_key = search_database_rebuild_key
      task.current_step_title = "Index chat messages"
      if reason == "version_mismatch" && !task.checkpoint["chats_prepared"]
        prepare_content_version!
        task.checkpoint_will_change!
        task.checkpoint["chats_prepared"] = true
        task.checkpoint["last_chat_message_id"] = 0
      end

      processed = 0
      scope = search_eligible_scope.where("chat_messages.id > ?", task.checkpoint["last_chat_message_id"].to_i)
      scope.order("chat_messages.id").limit(SearchIndexWriteLimits.clamp_rows(task.batch_size)).find_each do |message|
        task.checkpoint_will_change!
        task.checkpoint["last_chat_message_id"] = message.id
        processed += 1
        insert(message) if indexable?(message) && !indexed?(message.id)
      end
      done = !search_eligible_scope.where("chat_messages.id > ?", task.checkpoint["last_chat_message_id"].to_i).exists?
      if done
        finish_content_version!
        task.checkpoint_will_change!
        task.checkpoint["chats_done"] = true
      end
      MaintenanceTasks::Definitions::Base::Result.new(
        done: false,
        processed: processed.nonzero? || (done ? 1 : 0),
        failed: 0,
        message: "Indexed #{processed} chat message(s).",
        level: "progress"
      )
    end

    # Invalidates only assistant messages written by an older content
    # serializer. The in-progress value makes interruption safe: a retry
    # resumes the backfill instead of deleting rows it already repaired.
    def prepare_content_version!
      return false if metadata_value(CONTENT_VERSION_KEY) == CONTENT_VERSION

      connection.transaction do
        unless metadata_value(CONTENT_VERSION_KEY) == CONTENT_VERSION_REINDEXING
          message_ids = connection.select_values("SELECT chat_message_id FROM chat_message_fts WHERE role = 'assistant'")
          connection.exec_delete(
            "DELETE FROM chat_message_fts WHERE role = 'assistant'",
            "ChatMessageSearchIndex Invalidate Assistant Rows"
          )
          message_ids.each do |message_id|
            connection.exec_delete(
              "DELETE FROM chat_search_metadata WHERE key = ?",
              "ChatMessageSearchIndex Invalidate Assistant Marker",
              [ bind(indexed_message_key(message_id)) ]
            )
          end
          write_metadata(CONTENT_VERSION_KEY, CONTENT_VERSION_REINDEXING)
        end
        write_metadata(BACKFILL_CURSOR_KEY, "0")
      end

      true
    end

    def finish_content_version!
      write_metadata(CONTENT_VERSION_KEY, CONTENT_VERSION)
    end

    private

    def write_messages!(user_id, messages)
      rows = messages.flat_map do |message|
        [ bind(indexed_content(message)), bind(user_id), bind(message.chat_session_id),
          bind(message.id), bind(message.role), bind(message.created_at&.iso8601) ]
      end
      connection.exec_insert(
        "INSERT INTO chat_message_fts (content, user_id, chat_session_id, chat_message_id, role, created_at) " \
        "VALUES #{([ '(?, ?, ?, ?, ?, ?)' ] * messages.size).join(', ')}",
        "ChatMessageSearchIndex Insert", rows
      )
      now = Time.current.iso8601
      connection.exec_insert(
        "INSERT OR REPLACE INTO chat_search_metadata (key, value) VALUES #{([ '(?, ?)' ] * messages.size).join(', ')}",
        "ChatMessageSearchIndex Mark Indexed",
        messages.flat_map { |message| [ bind(indexed_message_key(message.id)), bind(now) ] }
      )
    end

    def indexed_message_key(message_id)
      "#{INDEXED_MESSAGE_KEY_PREFIX}#{message_id}"
    end

    def content_for(message)
      message.extract_text_from_content
    end

    def metadata_value(key)
      connection.select_value(
        "SELECT value FROM chat_search_metadata WHERE key = ?",
        "ChatMessageSearchIndex Metadata Value",
        [ bind(key) ]
      )
    end

    def write_metadata(key, value)
      connection.exec_insert(
        "INSERT OR REPLACE INTO chat_search_metadata (key, value) VALUES (?, ?)",
        "ChatMessageSearchIndex Write Metadata",
        [ bind(key), bind(value) ]
      )
    end

    def indexed_content(message)
      SearchIndexWriteLimits.prefix(content_for(message), index: "chat_message", record_id: message.id, field: :content)
    end
  end
end
