module MainBranchHealth
  class ActionProvider
    KEY = "health"
    COMMANDS = %w[graders repair ci].freeze

    def self.repositories(user)
      scope = Syrus::Host::RepositoryRecord.accessible_to(user).with_main_branch_health_enabled
      user.admin? ? scope : Pundit.policy_scope!(user, scope)
    end

    def self.identity(repo)
      { type: "health", id: repo.id.to_s, revision: repo.last_health_checked_sha.presence || "pending" }
    end

    def self.available(repo)
      return COMMANDS.index_with { I18n.t("api.repositories.archived_first", slug: repo.slug) } if repo.archived?

      rows = {
        "graders" => repo.last_health_checked_sha.present? || I18n.t("api.repositories.no_sha_to_grade"),
        "ci" => !repo.ci_health_not_configured? || I18n.t("api.repositories.ci_not_configured", slug: repo.slug)
      }
      if repo.main_branch_repair_enabled? && repo.main_health_broken?
        status = MainHealthChangedService.new(repo).repair_status
        rows["repair"] = status[:can_request] || I18n.t("api.repositories.main_branch_repair_unavailable", slug: repo.slug)
      end
      rows
    end

    def self.discover(context)
      scope = repositories(context.user)
      target = context.current
      if target&.dig(:type) == "health"
        repo = scope.find_by(id: target[:id])
        return repo && identity(repo) == target ? available(repo) : {}
      end

      rows = {}
      scope = scope.active
      rows["graders"] = true if scope.where(id: RepositoryState.where.not(last_health_checked_sha: [ nil, "" ]).select(:repository_id)).exists?
      rows["ci"] = true if scope.where(id: RepositoryState.where.not(ci_health: "not_configured").select(:repository_id)).exists?
      rows["repair"] = true if scope.with_broken_main_branch_repair.exists?
      rows
    end

    def self.lookup(key, query, context)
      term = "%#{Syrus::Host::Record.sanitize_sql_like(query)}%"
      scope = repositories(context.user).active.where("owner LIKE ? OR name LIKE ?", term, term)
      scope = scope.with_broken_main_branch_repair if key == "repair"
      scope = scope.where(id: RepositoryState.where.not(last_health_checked_sha: [ nil, "" ]).select(:repository_id)) if key == "graders"
      scope = scope.where(id: RepositoryState.where.not(ci_health: "not_configured").select(:repository_id)) if key == "ci"
      scope.order(:id).limit(context.limit).filter_map do |repo|
        break [] if context.cancelled?
        next unless available(repo)[key] == true

        identity(repo).merge(label: [ repo.slug, repo.last_health_checked_sha&.first(8) ].compact.join(" · "))
      end
    end
  end
end
