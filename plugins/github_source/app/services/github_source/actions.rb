module GithubSource
  class Actions
    KEY = "github"
    REPOSITORY_KEYS = %w[poll sync clone].freeze
    ISSUE_KEYS = %w[delegate close copy discuss].freeze

    def self.discover(context)
      new(context).discover
    end

    def self.lookup(key, query, context)
      new(context).lookup(key, query)
    end

    def self.identity(repository, issue)
      revision = Digest::SHA256.hexdigest([ repository.slug, repository.trigger_label, issue.github_id,
        issue.updated_at.utc.iso8601(6), issue.state, issue.labels, issue.title ].to_json)
      { type: "githubIssue", id: "#{repository.id}:#{issue.number}", revision: revision }
    end

    def self.selection(repository, targets, limit: 40)
      return unless targets.size.between?(1, limit)

      numbers = targets.map { |target| target[:id].to_s.split(":").last.to_i }
      issues = Issue.where(repository: repository, number: numbers).index_by(&:number)
      return unless issues.size == targets.size

      targets.zip(numbers).map do |target, number|
        issue = issues[number]
        return unless issue && identity(repository, issue) == target

        issue
      end
    end

    def initialize(context)
      @context = context
      @repositories = Syrus::Host::Repositories.accessible_to(context.user).active
        .where(vcs: "git", id: InputSources::Github.select(:repository_id))
      if context.current&.dig(:type) == "repository"
        repo = @repositories.find_by(id: context.current[:id])
        if repo && context.current[:revision].split("|").first == repo.updated_at.utc.iso8601(6)
          @current = repo
          @repositories = @repositories.where(id: repo.id)
        else
          @repositories = @repositories.none
        end
      end
      @write = @repositories.where(id: Syrus::Host::Repositories.writable_by(context.user).select(:id))
    end

    def discover
      rows = {}
      return rows unless @repositories.exists?

      rows["clone"] = true
      rows["poll"] = true if admins.exists?
      rows["sync"] = true if admins.where.not(upstream_repository_id: nil).exists?
      selection = @context.selection
      return rows if selection.any? { |target| target[:type] == "githubIssuePage" }

      if selection.any? { |target| target[:type] == "githubIssue" }
        repo = @repositories.find_by(id: selection.first[:id].split(":").first)
        selected = repo && self.class.selection(repo, selection)
        return rows unless selected

        rows.merge!("copy" => true, "discuss" => true) if selection.one?
        if @write.exists?(id: repo.id) && selected.all? { |issue| issue.state == "open" }
          rows[selection.one? ? "close" : "closeSelected"] = true
          if selected.none? { |issue| issue.delegated?(repo.trigger_label) }
            rows[selection.one? ? "delegate" : "delegateSelected"] = true
          end
        end
      else
        rows.merge!("copy" => true, "discuss" => true) if issues(@repositories).exists?
        rows["close"] = true if issues(@write).open.exists?
        rows["delegate"] = true if rows["close"] && delegatable.exists?
      end
      rows
    end

    def lookup(key, query)
      return [] if @context.cancelled?
      return repository_choices(key, query) if REPOSITORY_KEYS.include?(key)
      return [] unless ISSUE_KEYS.include?(key)

      scope = %w[delegate close].include?(key) ? issues(@write).open : issues(@repositories)
      scope = delegatable if key == "delegate"
      if (match = /\A([^\/]+)\/([^#]+)#(\d+)\z/.match(query))
        scope = scope.where(repository_id: @repositories.where(owner: match[1], name: match[2]).select(:id), number: match[3])
      elsif (match = /\A@(\d+):(\d+)\z/.match(query))
        scope = scope.where(repository_id: match[1], number: match[2])
      elsif query.match?(/\A#?\d+\z/)
        scope = scope.where(number: query.delete_prefix("#"))
      else
        scope = scope.where("LOWER(title) LIKE ?", "%#{Issue.sanitize_sql_like(query.downcase)}%")
      end
      scope.preload(repository: :github_input_source).order(id: :desc).limit(@context.limit).map do |issue|
        repo = issue.repository

        self.class.identity(repo, issue).merge(label: "#{repo.slug}##{issue.number} #{issue.title}".truncate(256))
      end
    end

    private

    def issues(scope)
      Issue.where(repository_id: scope.select(:id))
    end

    def delegatable
      scope = issues(@write).open
      query = IssueDelegationQuery.for(Issue.connection)
      return scope.joins(repository: :github_input_source).where.not(query.source_condition) unless @current

      scope.where.not(query.condition(@current.trigger_label))
    end

    def admins
      return @repositories if @context.user.admin?

      scope = Syrus::Host::RepositoryPolicy::Scope.new(@context.user, Syrus::Host::RepositoryRecord).resolve
      @repositories.where(id: scope.select(:id))
    end

    def repository_choices(key, query)
      scope = key == "clone" ? @repositories : admins
      scope = scope.where.not(upstream_repository_id: nil) if key == "sync"
      if query.match?(/\A#\d+\z/)
        scope = scope.where(id: query.delete_prefix("#"))
      else
        owner, name = query.downcase.split("/", 2)
        pattern = "%#{Issue.sanitize_sql_like(owner.to_s)}%"
        scope = name ? scope.where("LOWER(owner) LIKE ? AND LOWER(name) LIKE ?", pattern, "%#{Issue.sanitize_sql_like(name)}%") :
          scope.where("LOWER(owner) LIKE :q OR LOWER(name) LIKE :q", q: pattern)
      end
      scope.order(:owner, :name).limit(@context.limit).map do |repo|
        { type: "repository", id: repo.id.to_s, revision: repo.updated_at.utc.iso8601(6), label: repo.slug }
      end
    end
  end
end
