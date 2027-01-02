module OperatorBriefing
  class ActionProvider
    KEY = "briefings"
    READING = %w[dive discuss feedback].freeze

    def self.repositories(user)
      Syrus::Host::Repositories.accessible_to(user)
        .where(id: BriefingSubscription.enabled.where(user:).select(:repository_id))
    end

    def self.readings(user)
      # Match the newest live reading shown on each repository tab, even
      # when a previous briefing has not yet finished closing.
      live = Briefing.for_owner(user).joins(:job).where.not(jobs: { state: Syrus::Host::Jobs.terminal_states })
      ranked = live.select("operator_briefing_briefings.id, ROW_NUMBER() OVER (" \
        "PARTITION BY operator_briefing_briefings.repository_id ORDER BY operator_briefing_briefings.created_at DESC, operator_briefing_briefings.id DESC) AS position_in_repo")
      live.where(repository_id: repositories(user).select(:id))
        .where(id: Briefing.from(ranked, :ranked).where("ranked.position_in_repo = 1").select("ranked.id"))
    end

    def self.identity(briefing, revision = briefing.latest_revision)
      { type: "briefing", id: briefing.id.to_s, revision: revision&.id&.to_s || "pending" }
    end

    def self.source_identity(source)
      { type: "briefing_source", id: source.id.to_s, revision: source.updated_at.iso8601(6) }
    end

    def self.repository_identity(repo)
      { type: "briefing_repository", id: repo.id.to_s, revision: repo.slug }
    end

    def self.discover(context)
      user = context.user
      target = context.current
      rows = { "sources" => true }
      rows["subscription"] = true if Syrus::Host::Repositories.accessible_to(user).exists?
      repos = repositories(user)
      if target&.dig(:type) == "briefing_repository"
        repo = repos.find_by(id: target[:id])
        rows["regenerate"] = true if repo && repository_identity(repo) == target
      elsif repos.exists?
        rows["regenerate"] = true
      end
      pending = SourcePreference.pending_for_user(user)
      if target&.dig(:type) == "briefing_source"
        source = pending.find_by(id: target[:id])
        rows["confirm"] = true if source && source_identity(source) == target
      elsif pending.exists?
        rows["confirm"] = true
      end
      target = context.focus if context.focus&.dig(:type) == "briefing"
      scope = readings(user)
      if target&.dig(:type) == "briefing"
        record = scope.find_by(id: target[:id])
        return rows unless record && identity(record) == target
        scope = scope.where(id: record.id)
      end
      if scope.exists?
        rows["discuss"] = rows["feedback"] = true
        rows["dive"] = true if scope.joins(:revisions).exists?
      end
      rows
    end

    def self.lookup(key, query, context)
      term = "%#{Briefing.sanitize_sql_like(query)}%"
      if key == "confirm"
        return SourcePreference.pending_for_user(context.user).where("source_key LIKE ?", term).limit(context.limit).map do |source|
          state = I18n.t("api.operator_briefing.#{source.enabled? ? 'enable' : 'disable'}")
          source_identity(source).merge(label: "#{state} #{source.source_key.humanize} · #{source.weight} (##{source.id})")
        end
      end
      repos = repositories(context.user).where("owner LIKE ? OR name LIKE ?", term, term)
      if key == "regenerate"
        return repos.order(:id).limit(context.limit).map { |repo| repository_identity(repo).merge(label: repo.slug) }
      end
      return [] unless READING.include?(key)

      scope = readings(context.user).where(repository_id: repos.select(:id))
      scope = scope.joins(:revisions).distinct if key == "dive"
      records = scope.includes(:repository).order(id: :desc).limit(context.limit).to_a
      revisions = BriefingRevision.latest_for(records.map(&:id))
      records.map do |record|
        identity(record, revisions[record.id]).merge(label: "#{record.slug} · #{record.repository.slug}")
      end
    end
  end
end
