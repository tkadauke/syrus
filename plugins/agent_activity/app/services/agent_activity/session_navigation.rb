module AgentActivity
  class SessionNavigation
    include Syrus::Host::Navigation

    PATHS = { mine: "/agent_activity", admin: "/admin/agent_activity" }.freeze
    TYPES = { mine: "agent_activity.session", admin: "agent_activity.admin_session" }.freeze

    def self.navigation
      { key: "sessions", owns: TYPES.values.map { |type| "entity:#{type}" },
        routes: PATHS.values.map { |path| "#{path}/sessions/:id" },
        minQueryLength: 6, pattern: "^[AaSs]" }
    end

    def self.search(query, context)
      number = query[/\A(?:agent|session)[ -]?([1-9]\d{0,18})\z/i, 1]
      return [] unless number

      admin_page = context.page&.match?(%r{\A(?:/app-shell)?/admin/agent_activity(?:[/?]|\z)})
      scope = admin_page && context.user.admin? ? :admin : :mine
      visible_ids(scope, [ number ], context).map do |id|
        { id: Syrus::Host::Navigation.entity(TYPES.fetch(scope), id), matchKind: "exact" }
      end
    end

    def self.resolve(ids, context)
      TYPES.flat_map do |scope, type|
        next [] if scope == :admin && !context.user.admin?

        numbers = ids.first(context.limit).filter_map { |id| id[/\Aentity:#{Regexp.escape(type)}:([1-9]\d{0,18})\z/, 1] }
        visible_ids(scope, numbers, context).map do |id|
          { id: Syrus::Host::Navigation.entity(type, id), category: "all", icon: "activity",
            title: I18n.t("services.agent_activity.session", id: id),
            breadcrumbs: [ I18n.t("services.agent_activity.#{scope}") ],
            slug: "SESSION-#{id}", url: "#{PATHS.fetch(scope)}/sessions/#{id}" }
        end
      end
    end

    def self.visible_ids(scope, numbers, context)
      return [] if numbers.empty? || context.cancelled?

      SessionsQuery.visible_relation(scope:, user: context.user).where(id: numbers).limit(context.limit).pluck(:id)
    end
    private_class_method :visible_ids
  end
end
