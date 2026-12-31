module OperatorBriefing
  class TopicNavigation
    ENTITY = "operator_briefing.topic"
    MATCH_KINDS = %w[exact prefix fuzzy].freeze

    def self.navigation
      { key: "topics", owns: [ "entity:#{ENTITY}" ], routes: [ "/briefing/topics/:id" ], minQueryLength: 1 }
    end

    def self.search(query, context)
      term = query.strip
      return [] if term.empty? || context.cancelled?

      pattern = BriefingTopic.sanitize_sql_like(term, "!")
      title = BriefingTopic.arel_table[:title]
      rank = Arel::Nodes::Case.new
        .when(title.matches(pattern, "!")).then(0)
        .when(title.matches("#{pattern}%", "!")).then(1)
        .else(2)
      visible_topics(context).where(title.matches("%#{pattern}%", "!"))
        .order(rank, :title, :id).limit(context.limit).pluck(:id, rank).map do |id, priority|
          { id: Syrus::Host::Navigation.entity(ENTITY, id), matchKind: MATCH_KINDS.fetch(priority) }
        end
    end

    def self.resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aentity:operator_briefing\.topic:([1-9]\d{0,18})\z/, 1] }
      repositories = Syrus::Host::Repositories.arel_table
      visible_topics(context).where(id: numbers).joins(:repository)
        .pluck(:id, :title, :slug, :repository_id, repositories[:owner], repositories[:name])
        .map do |id, title, slug, repository_id, owner, name|
          repository = "#{owner}/#{name}"
          {
            id: Syrus::Host::Navigation.entity(ENTITY, id), title:, slug:, category: "all",
            url: "/briefing/topics/#{id}", icon: "operator_briefing",
            repository:, repositoryId: repository_id,
            breadcrumbs: [ I18n.t("services.operator_briefing.navigation.briefing"), repository ],
            subtitle: I18n.t("services.operator_briefing.navigation.topic", slug:)
          }
        end
    end

    def self.visible_topics(context)
      BriefingTopic.visible_to(context.user).where(repository_id: context.repository_ids)
    end
    private_class_method :visible_topics
  end
end
