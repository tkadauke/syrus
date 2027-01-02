module Terminal
  module SessionActions
    KEY = "sessions"

    module_function

    def scope(user)
      sessions = Session.where(user: user)
      Terminal.managed_session_ids ? sessions.where.not(id: Terminal.managed_session_ids.call) : sessions
    end

    def revision(session) = session.updated_at.utc.iso8601(6)

    def discover(context)
      return {} unless context.route.match?(%r{\A/(?:app-shell/)?terminal/?\z}i)

      rows = {}
      rows["create"] = true if context.user.admin?
      sessions = scope(context.user)
      rows["remove"] = true if sessions.finished.exists?
      target = context.focus
      return rows unless target && target[:type] == "terminal"

      session = sessions.running.find_by(id: target[:id])
      return rows unless session && session.id.to_s == target[:id] && revision(session) == target[:revision]

      rows.merge(%w[terminate rename split copy clear find].index_with(true))
    end

    def lookup(key, query, context)
      return [] unless key == "remove" && !context.cancelled?

      term = Session.sanitize_sql_like(query.strip.downcase, "!")
      sessions = scope(context.user).finished
      sessions = sessions.where("LOWER(name) LIKE ? ESCAPE '!'", "%#{term}%") if term.present?
      sessions.order(finished_at: :desc, id: :desc).limit(context.limit).map do |session|
        { type: "terminal", id: session.id.to_s, revision: revision(session), label: "##{session.id} · #{session.name}".truncate(256) }
      end
    end
  end
end
