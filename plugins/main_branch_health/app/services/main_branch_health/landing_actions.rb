module MainBranchHealth
  class LandingActions
    KEY = "landing"

    def self.discover(context)
      scope(context).exists? ? { "resume" => true } : {}
    end

    def self.lookup(key, query, context)
      return [] unless key == "resume" && !context.cancelled?

      repos = scope(context)
      if query.match?(/\A#\d+\z/)
        repos = repos.where(id: query.delete_prefix("#"))
      else
        owner, name = query.downcase.split("/", 2)
        pattern = "%#{RepositoryState.sanitize_sql_like(owner.to_s)}%"
        repos = if name
          repos.where("LOWER(owner) LIKE ? AND LOWER(name) LIKE ?", pattern, "%#{RepositoryState.sanitize_sql_like(name)}%")
        else
          repos.where("LOWER(owner) LIKE :q OR LOWER(name) LIKE :q", q: pattern)
        end
      end
      repos.order(:owner, :name).limit(context.limit).map do |repo|
        { type: "repository", id: repo.id.to_s, revision: repo.updated_at.utc.iso8601(6), label: repo.slug }
      end
    end

    def self.scope(context)
      paused = RepositoryState.where(main_branch_health_enabled: true, landing_paused: true).select(:repository_id)
      repos = Syrus::Host::Repositories.accessible_to(context.user).active.where(id: paused)
      unless context.user.admin?
        admins = Syrus::Host::RepositoryPolicy::Scope.new(context.user, Syrus::Host::RepositoryRecord).resolve
        repos = repos.where(id: admins.select(:id))
      end
      if context.current&.dig(:type) == "repository"
        repo = repos.find_by(id: context.current[:id])
        return repos.none unless repo && repo.updated_at.utc.iso8601(6) == context.current[:revision].split("|").first

        repos = repos.where(id: repo.id)
      end
      repos
    end
  end
end
