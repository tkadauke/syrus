module AgentInsights
  class ActionProvider
    KEY = "insights"
    REPOSITORY = %w[run schedule].freeze
    SUGGESTION = %w[review discuss preview promote].freeze

    def self.repositories(user, key)
      scope = Syrus::Host::Repositories.accessible_to(user).active
      return Pundit.policy_scope!(user, scope) if key == "schedule" && !user.admin?
      return scope unless key == "run"

      scope.where.not(id: Syrus::Host::Jobs.where(kind: "agent_insight").where.not(state: "closed").select(:repository_id))
    end

    def self.suggestions(user, key)
      scope = user.admin? ? Suggestion.all : SlugType.visible_to(user)
      if key == "review"
        scope = SlugType.visible_to(user).where(repository_id: Syrus::Host::Repositories.writable_by(user).select(:id), state: %w[pending dismissed])
      end
      if key == "promote"
        return Suggestion.none unless user.admin? && Syrus::Host::Memory.selected_provider(user:) == "agent_memory"

        scope = scope.where.not(memory_suggestion: [ nil, "" ])
      end
      scope
    end

    def self.identity(record)
      { type: "insight", id: record.id.to_s, revision: record.updated_at.iso8601(6) }
    end

    def self.repository_identity(repo)
      { type: "insight_repository", id: repo.id.to_s, revision: repo.slug }
    end

    def self.discover(context)
      rows = {}
      current = context.current
      REPOSITORY.each do |key|
        scope = repositories(context.user, key)
        if current&.dig(:type) == "insight_repository"
          repo = scope.find_by(id: current[:id])
          rows[key] = true if repo && repository_identity(repo) == current
          if key == "run" && !repo
            busy = Syrus::Host::Repositories.accessible_to(context.user).active.find_by(id: current[:id])
            rows[key] = I18n.t("api.agent_insights.analysis_running") if busy && repository_identity(busy) == current
          end
        elsif scope.exists?
          rows[key] = true
        end
      end
      current = context.focus if context.focus&.dig(:type) == "insight"
      SUGGESTION.each do |key|
        scope = suggestions(context.user, key)
        if current&.dig(:type) == "insight"
          record = scope.find_by(id: current[:id])
          rows[key] = true if record && identity(record) == current
        elsif scope.exists?
          rows[key] = true
        end
      end
      rows
    end

    def self.lookup(key, query, context)
      if REPOSITORY.include?(key)
        term = "%#{Suggestion.sanitize_sql_like(query)}%"
        return repositories(context.user, key).where("owner LIKE ? OR name LIKE ?", term, term)
          .order(:id).limit(context.limit).map { |repo| repository_identity(repo).merge(label: repo.slug) }
      end
      return [] unless SUGGESTION.include?(key)

      # Filter only redacted titles, as in the navigation provider.
      results = []
      suggestions(context.user, key).find_each(batch_size: 50) do |record|
        break if context.cancelled?
        label = "#{SlugType.slug(record.id)} · #{record.redacted_title}".truncate(240)
        results << identity(record).merge(label:) if label.downcase.include?(query.downcase)
        break if results.size == context.limit
      end
      results
    end
  end
end
