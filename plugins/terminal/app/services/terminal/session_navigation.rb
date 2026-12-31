module Terminal
  module SessionNavigation
    module_function

    # The SDK only accepts dynamic IDs as whole path segments. The route
    # replaces this bookmark with the Terminal page's session query.
    def navigation
      { key: "sessions", owns: [ "entity:terminal.session" ], routes: [ "/terminal/sessions/:id" ], minQueryLength: 1 }
    end

    def search(query, context)
      term = query.strip
      return [] if term.empty? || context.cancelled?

      sessions = Session.running_for(context.user)
      number = term[/\A(?:terminal[ -]?|#)?([1-9]\d{0,18})\z/i, 1]
      if number
        sessions = sessions.where(id: number)
      else
        literal = Session.sanitize_sql_like(term.downcase, "!")
        sessions = sessions.where("LOWER(name) LIKE ? ESCAPE '!'", "%#{literal}%")
      end

      sessions.order(started_at: :desc, id: :desc).limit(context.limit).pluck(:id, :name).map do |id, name|
        kind = number || name.casecmp?(term) ? "exact" : "fuzzy"
        { id: identity(id), matchKind: kind }
      end
    end

    def resolve(ids, context)
      return [] if context.cancelled?

      numbers = ids.first(context.limit).filter_map { |id| id[/\Aentity:terminal\.session:([1-9]\d{0,18})\z/, 1] }
      Session.running_for(context.user).where(id: numbers).pluck(:id, :name).map do |id, name|
        {
          id: identity(id), title: name.squish, category: "all", icon: "terminal",
          breadcrumbs: [ I18n.t("terminal.navigation.parent") ],
          subtitle: I18n.t("terminal.navigation.session", id: id),
          url: "/terminal/sessions/#{id}"
        }
      end
    end

    def identity(id) = Syrus::Host::Navigation.entity("terminal.session", id)
  end
end
