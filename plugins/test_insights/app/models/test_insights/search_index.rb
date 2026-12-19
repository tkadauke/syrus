module TestInsights
  class SearchIndex < Syrus::Host::SearchRecord
    self.table_name = "test_identity_fts"

    include Syrus::Host::FtsQueryParser

    class << self
      def upsert(test_identity)
        connection.transaction do
          delete(test_identity.id)
          insert(test_identity)
        end
      end

      def upsert_many(test_identities)
        test_identities = Array(test_identities)
        return if test_identities.empty?

        connection.transaction do
          delete_many(test_identities.map(&:id))
          test_identities.each { |test_identity| insert(test_identity) }
        end
      end

      def rebuild!
        connection.transaction do
          connection.execute("DELETE FROM test_identity_fts")
          TestIdentity.includes(:repository).find_each { |test_identity| insert(test_identity) }
        end
      end

      def delete(test_identity_id)
        connection.exec_delete(
          "DELETE FROM test_identity_fts WHERE test_identity_id = ?",
          "SearchIndex Delete",
          [ bind(test_identity_id) ]
        )
      end

      def delete_many(test_identity_ids)
        ids = Array(test_identity_ids).filter_map { |id| Integer(id, exception: false) }.uniq
        return if ids.empty?

        ids.each_slice(500) do |slice|
          placeholders = ([ "?" ] * slice.size).join(", ")
          connection.exec_delete(
            "DELETE FROM test_identity_fts WHERE test_identity_id IN (#{placeholders})",
            "SearchIndex Delete Many",
            slice.map { |id| bind(id) }
          )
        end
      end

      def search(query, user:, limit: 20, snippet_start: "<mark>", snippet_end: "</mark>", snippet_tokens: 16)
        repository_ids = Syrus::Host::RepositoryRecord.accessible_repository_ids_for(user).ids
        return [] if repository_ids.empty?

        repository_id_list = repository_ids.map(&:to_i).join(", ")
        binds = [
          bind(snippet_start.to_s),
          bind(snippet_end.to_s),
          bind(snippet_tokens.to_i),
          bind(parse_fts_query(query))
        ]

        limit_sql = ""
        if limit.present?
          limit_sql = "LIMIT ?"
          binds << bind(limit.to_i)
        end

        rows = connection.exec_query(
          <<~SQL.squish,
            SELECT
              test_identity_id,
              bm25(test_identity_fts) AS rank,
              snippet(test_identity_fts, -1, ?, ?, '...', ?) AS snippet
            FROM test_identity_fts
            WHERE test_identity_fts MATCH ? AND repository_id IN (#{repository_id_list})
            ORDER BY rank ASC, last_seen_at DESC, test_identity_id DESC
            #{limit_sql}
          SQL
          "SearchIndex Search",
          binds
        )

        rows.map(&:symbolize_keys)
      end

      private

      def insert(test_identity)
        connection.exec_insert(
          <<~SQL.squish,
            INSERT INTO test_identity_fts (
              name,
              suite_name,
              file_path,
              test_identity_id,
              user_id,
              repository_id,
              last_status,
              last_seen_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
          SQL
          "SearchIndex Insert",
          [
            bind(test_identity.name.to_s),
            bind(test_identity.suite_name.to_s),
            bind(test_identity.file_path.to_s),
            bind(test_identity.id),
            bind(test_identity.repository.user_id),
            bind(test_identity.repository_id),
            bind(test_identity.last_status.to_s),
            bind(test_identity.last_seen_at&.iso8601)
          ]
        )
      end
    end
  end
end
