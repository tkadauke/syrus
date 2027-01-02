module BuildCache
  class Actions
    KEY = "cache"

    def self.discover(context)
      return {} unless context.user.admin? && !Syrus::Host::Current.delegated_repository_ids && BuildCache.enabled?

      rows = { "request" => true }
      rows["settings"] = true if Syrus::Host::RepositoryRecord.accessible_to(context.user).active.exists?
      current = context.current
      if current&.dig(:type) == "cache_repository"
        repo = Syrus::Host::RepositoryRecord.accessible_to(context.user).active.find_by(id: current[:id])
        rows.delete("settings") unless repo && Syrus::Host::RepositoryPolicy.new(context.user, repo).admin? && revision(repo) == current[:revision]
      end
      pending = ClearRequest.pending.first
      return rows unless pending

      rows["request"] = I18n.t("build_cache.pending")
      if current&.dig(:type) == "cache_clear"
        return rows unless pending.id.to_s == current[:id] && pending.updated_at.iso8601(6) == current[:revision]
      end
      rows["cancel"] = true
      rows["confirm"] = pending.xcode_local? || Client.configured? || I18n.t("build_cache.unconfigured")
      rows
    end

    def self.lookup(key, query, context)
      return [] unless discover(context)[key] == true

      if key == "settings"
        owner, name = query.strip.downcase.split("/", 2)
        term = owner.to_s
        scope = Syrus::Host::RepositoryRecord.accessible_to(context.user).active
        matching = if name
          scope.where("INSTR(LOWER(owner), ?) > 0 AND INSTR(LOWER(name), ?) > 0", term, name)
        else
          scope.where("INSTR(LOWER(owner), ?) > 0 OR INSTR(LOWER(name), ?) > 0", term, term)
        end
        repos = matching.order(:owner, :name).limit(context.limit).to_a
        settings = RepositorySettings.where(repository_id: repos.map(&:id)).index_by(&:repository_id)
        return repos.filter_map do |repo|
          next if context.cancelled? || !Syrus::Host::RepositoryPolicy.new(context.user, repo).admin?

          { type: "cache_repository", id: repo.id.to_s, revision: revision(repo, settings[repo.id]), label: "#{repo.owner}/#{repo.name}" }
        end
      end
      return [] unless %w[confirm cancel].include?(key)

      ClearRequest.pending.limit(1).filter_map do |request|
        label = "##{request.id} · #{request.scope} · #{request.reason}".truncate(256)
        next unless label.downcase.include?(query.strip.downcase)

        { type: "cache_clear", id: request.id.to_s, revision: request.updated_at.iso8601(6), label: }
      end
    end

    def self.revision(repo, settings = RepositorySettings.for_repository(repo))
      Digest::SHA256.hexdigest([repo.id, repo.owner, repo.name, settings&.id, settings&.updated_at&.utc&.iso8601(6)].to_json)
    end
  end
end
