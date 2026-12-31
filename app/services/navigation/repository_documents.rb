module Navigation
  module RepositoryDocuments
    extend self

    # Older uploads store the filename only on the Active Storage blob.
    FILENAME = "COALESCE(NULLIF(documents.filename, ''), active_storage_blobs.filename)"

    def navigation
      { key: "repository_documents", owns: %w[entity:repository_document],
        routes: [ "/repositories/:id/documents/:id" ], minQueryLength: 1 }
    end

    def search(query, context)
      term = query.strip.downcase
      return [] if term.empty? || context.cancelled?

      escaped = Document.sanitize_sql_like(term, "!")
      matches = "LOWER(documents.title) LIKE ? ESCAPE '!' OR LOWER(#{FILENAME}) LIKE ? ESCAPE '!'"
      rank = Document.sanitize_sql_array([
        "CASE WHEN LOWER(documents.title) = ? OR LOWER(#{FILENAME}) = ? THEN 0 WHEN #{matches} THEN 1 ELSE 2 END",
        term, term, "#{escaped}%", "#{escaped}%"
      ])
      visible(context).where(matches, "%#{escaped}%", "%#{escaped}%")
        .order(Arel.sql(rank), id: :desc).limit(context.limit)
        .pluck(:id, Arel.sql(rank)).map do |id, score|
          { id: identity(id), matchKind: %w[exact prefix fuzzy].fetch(score) }
        end
    end

    def resolve(ids, context)
      numbers = ids.filter_map { |key| key[/\Aentity:repository_document:([1-9]\d{0,18})\z/, 1] }
      return [] if numbers.empty? || context.cancelled?

      visible(context).where(id: numbers).limit(context.limit).pluck(:id, :title, Arel.sql(FILENAME), :attachable_id,
        "repositories.owner", "repositories.name").map do |id, title, filename, repository_id, owner, name|
        slug = "#{owner}/#{name}"
        { id: identity(id), category: "all", title:, subtitle: ActiveStorage::Filename.new(filename).to_s,
          repositoryId: repository_id, repository: slug,
          breadcrumbs: [ slug, I18n.t("api.navigation.repository_documents") ],
          url: "/repositories/#{repository_id}/documents/#{id}" }
      end
    end

    private

    def identity(id) = Syrus::Host::Navigation.entity("repository_document", id)

    def visible(context)
      Document.joins(:file_blob).joins("INNER JOIN repositories ON repositories.id = documents.attachable_id")
        .where(attachable_type: "Repository", kind: "file", attachable_id: context.repository_ids)
        .merge(Repository.accessible_to(context.user))
    end
  end
end
