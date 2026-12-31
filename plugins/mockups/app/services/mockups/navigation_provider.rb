module Mockups
  class NavigationProvider
    TYPE = "mockups.mockup".freeze
    MATCH_KINDS = %w[exact exact prefix fuzzy].freeze

    def self.navigation
      { key: "saved", owns: [ "entity:#{TYPE}" ], routes: [ "/mockups/:id" ], minQueryLength: 1 }
    end

    def self.search(query, context)
      term = query.strip.downcase
      return [] if term.empty? || context.cancelled?

      table = Mockup.arel_table
      title = table[:title].lower
      literal = Mockup.sanitize_sql_like(term, "!")
      matches = title.matches("%#{literal}%", "!")
      rank = Arel::Nodes::Case.new
      number = Mockup.id_from_ref(term)
      if number && number.between?(1, 2**63 - 1)
        reference = table[:id].eq(number)
        matches = matches.or(reference)
        rank.when(reference).then(0)
      end
      rank.when(title.eq(term)).then(1).when(title.matches("#{literal}%", "!")).then(2).else(3)

      visible(context).where(matches).order(rank).recent_first.limit(context.limit).pluck(:id, rank).map do |id, score|
        { id: Syrus::Host::Navigation.entity(TYPE, id), matchKind: MATCH_KINDS.fetch(score) }
      end
    end

    def self.resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aentity:mockups\.mockup:([1-9]\d{0,18})\z/, 1] }
      visible(context).where(id: numbers).select(:id, :title).map do |mockup|
        {
          id: Syrus::Host::Navigation.entity(TYPE, mockup.id), category: "all",
          title: mockup.title, slug: mockup.slug, url: "/mockups/#{mockup.slug}", icon: "mockup",
          parentId: Syrus::Host::Navigation.page("mockups.index"),
          breadcrumbs: [ I18n.t("mockups.navigation.parent") ]
        }
      end
    end

    def self.visible(context)
      Mockup.accessible_to(context.user).where.not(published_at: nil)
    end
    private_class_method :visible
  end
end
