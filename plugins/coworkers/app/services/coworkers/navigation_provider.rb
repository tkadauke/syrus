module Coworkers
  module NavigationProvider
    TYPE = "coworkers.coworker".freeze
    MATCH_KINDS = %w[exact prefix fuzzy].freeze

    module_function

    def navigation
      { key: "profiles", owns: [ "entity:#{TYPE}" ], routes: [ "/coworkers/:id" ], minQueryLength: 1 }
    end

    def search(query, context)
      text = query.strip.downcase
      term = text.delete_prefix("@")
      return [] if term.blank? || context.cancelled?

      table = Coworker.arel_table
      fields = [ table[:handle] ]
      fields << table[:name].lower unless text.start_with?("@")
      escaped = Coworker.sanitize_sql_like(term, "!")
      exact = fields.map { |field| field.eq(term) }.reduce(:or)
      prefix = fields.map { |field| field.matches("#{escaped}%", "!") }.reduce(:or)
      partial = fields.map { |field| field.matches("%#{escaped}%", "!") }.reduce(:or)
      rank = Arel::Nodes::Case.new.when(exact).then(0).when(prefix).then(1).else(2)

      visible(context).where(partial).order(rank, :name, :id).limit(context.limit).pluck(:id, rank).map do |id, score|
        { id: Syrus::Host::Navigation.entity(TYPE, id), matchKind: MATCH_KINDS.fetch(score) }
      end
    end

    def resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aentity:#{Regexp.escape(TYPE)}:([1-9]\d*)\z/, 1] }
      visible(context).where(id: numbers).pluck(:id, :name, :handle).map do |id, name, handle|
        { id: Syrus::Host::Navigation.entity(TYPE, id), category: "all", url: "/coworkers/#{id}",
          title: name, subtitle: "@#{handle}", icon: "team",
          parentId: Syrus::Host::Navigation.page("coworkers.index"),
          breadcrumbs: [ I18n.t("api.coworkers.navigation_parent") ] }
      end
    end

    def visible(context)
      CoworkerPolicy::Scope.new(context.user, Coworker.all).resolve
    end
    private_class_method :visible
  end
end
