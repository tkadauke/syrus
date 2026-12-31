module AgentInsights
  class NavigationProvider
    include Syrus::Host::Navigation

    def self.navigation
      { key: "insights", owns: %w[slug:INSIGHT], routes: [ "/s/:id" ], minQueryLength: 1 }
    end

    def self.search(query, context)
      term = query.strip.downcase
      return [] if term.empty? || context.cancelled?

      title = Suggestion.arel_table[:title].lower
      pattern = Suggestion.sanitize_sql_like(term, "!")
      priority = Arel::Nodes::Case.new.when(title.eq(term)).then(0)
        .when(title.matches("#{pattern}%", "!")).then(1).else(2)
      visible(context).where(title.matches("%#{pattern}%", "!"))
        .order(priority, :id).limit(context.limit).select(:id, :title).filter_map do |record|
          displayed = record.redacted_title.downcase
          next unless displayed.include?(term)

          kind = if displayed == term
            "exact"
          elsif displayed.start_with?(term)
            "prefix"
          else
            "fuzzy"
          end
          { id: key(record.id), matchKind: kind }
        end
    end

    def self.resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aslug:INSIGHT:([1-9]\d{0,18})\z/, 1] }
      records = visible(context).where(id: numbers).select(:id, :repository_id, :title).preload(:repository).to_a
      return [] if records.empty? || context.cancelled?

      pages = SlugType.pages_for(records)
      records.filter_map do |record|
        page = pages[record.id]
        next unless page

        slug = SlugType.slug(record.id)
        repository = record.repository.slug
        # The slug bookmark resolves the live page and fragment even after a reorder.
        { id: key(record.id), category: "all", title: record.redacted_title, slug:, url: "/s/#{slug}",
          repositoryId: record.repository_id, repository:,
          breadcrumbs: [ repository, I18n.t("api.agent_insights.navigation_label") ],
          subtitle: I18n.t("api.agent_insights.navigation_page", page:) }
      end
    end

    def self.visible(context)
      SlugType.visible_to(context.user).where(repository_id: context.repository_ids)
    end

    def self.key(id) = Syrus::Host::Navigation.slug("INSIGHT", id)
    private_class_method :visible, :key
  end
end
