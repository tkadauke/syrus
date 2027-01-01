module Navigation
  # Destinations that only exist inside a concrete parent: a repository, the
  # pages and registered plugin tabs of that repository, and the views of one
  # Job. The parent is part of every identity (`...:repository.7`, `...:job.12`),
  # so a saved destination keeps pointing at the repository or Job it was saved
  # for. The current page and repository in the request context are ranking
  # hints only; resolution never substitutes them for the parent in the ID.
  #
  # Nothing here creates or changes data. Repository tabs are read through the
  # same registrations the repository page renders (`Repositories::PluginRepoTabsPayload`),
  # so a disabled plugin or a tab the user cannot see is never returned.
  class Contexts
    CATEGORY = "navigation".freeze
    # Stop evaluating providers slightly before the dispatch deadline, so the
    # hits found so far are returned instead of being discarded by its timeout.
    DEADLINE_MARGIN = 0.08
    # A registered tab or nested view lives anywhere below its repository, at
    # most this many segments deep. `:id` matches one arbitrary segment.
    TAB_ROUTE_DEPTH = 4

    Row = Data.define(:id, :title, :url, :aliases, :description, :icon, :breadcrumbs, :parent_id, :scope,
      :subtitle, :slug, :repository, :admin, :order, :haystack)

    # Static repository pages: SPA routes registered next to the plugin tab
    # route in app/frontend/routes/App.tsx. Overview is the repository itself.
    # Skill creation is an action and memberships is a redirect, so neither is
    # listed. `settings` is the repository edit page and needs repository admin.
    RepositoryView = Data.define(:key, :suffix, :title_key, :icon, :order, :admin) do
      def title = I18n.t(title_key)
      def aliases = Array(I18n.t("navigation.contexts.repository.#{key}.aliases", default: [])).map(&:to_s)
      def description = I18n.t("navigation.contexts.repository.#{key}.description")
    end

    REPOSITORY_VIEWS = [
      RepositoryView.new("cognitive_debt", "/cognitive_debt", "api.repositories.tabs.cognitive_debt", "repository", 10, false),
      RepositoryView.new("target_graph", "/target_graph", "api.repositories.tabs.target_graph", "repository", 20, false),
      RepositoryView.new("documents", "/documents", "api.repositories.tabs.documents", "document", 30, false),
      RepositoryView.new("settings", "/edit", "navigation.contexts.repository.settings.title", "repository", 40, true)
    ].freeze

    # The Job detail tabs with a stable URL (`?tab=` or `/source`). The Job
    # itself is found by its slug. The timeline tab is administrator-only and
    # plugin tabs depend on the loaded Job, so neither is listed.
    JobView = Data.define(:key, :query, :suffix, :investigation_hidden) do
      def title = I18n.t("navigation.contexts.job.#{key}.title")
      def description = I18n.t("navigation.contexts.job.#{key}.description")
      def aliases = Array(I18n.t("navigation.contexts.job.#{key}.aliases", default: [])).map(&:to_s)
      def path(id) = "/jobs/#{id}#{suffix}#{query && "?tab=#{query}"}"
    end

    JOB_VIEWS = [
      JobView.new("workflows", "workflows", "", false),
      JobView.new("review", "review", "", true),
      JobView.new("conversation", "conversation", "", false),
      JobView.new("target_graph", "target_graph", "", false),
      JobView.new("attachments", "attachments", "", false),
      JobView.new("source", nil, "/source", false)
    ].freeze

    CORE_SEGMENTS = (REPOSITORY_VIEWS.map { |view| view.suffix.delete_prefix("/") } + %w[memberships skills]).freeze
    TAB_NAMESPACE = "page:core.repository_tab".freeze
    JOB_REFERENCE = /\bjob ?(\d{1,12})\b/
    PART = Syrus::Host::Navigation::PART

    def self.namespaces
      [ "repository", TAB_NAMESPACE ] +
        REPOSITORY_VIEWS.map { |view| "page:core.repository.#{view.key}" } +
        JOB_VIEWS.map { |view| "page:core.job.#{view.key}" }
    end

    # Route shapes the navigation may open: the fixed repository and Job pages
    # plus the open-ended paths below a repository that registered tabs declare.
    # Which tabs exist is decided per repository and user when rows are built
    # (enabled plugin, tab access, exact `paths` ownership), never sampled here,
    # so a tab that only one repository shows is authorized like any other.
    def self.routes(_user = nil)
      repository = [ "/repositories/:id", *REPOSITORY_VIEWS.map { |view| "/repositories/:id#{view.suffix}" } ]
      tabs = (1..TAB_ROUTE_DEPTH).map { |depth| "/repositories/:id#{'/:id' * depth}" }
      jobs = JOB_VIEWS.map { |view| "/jobs/:id#{view.suffix}#{view.query && "?tab=#{view.query}"}" }
      (repository + tabs + jobs).uniq
    end

    # Which concrete repositories and Jobs exist is decided per request.
    def self.navigation_for(user = nil, pages: nil) = navigation(user)

    def self.navigation(user = nil)
      { key: "contexts", owns: namespaces, routes: routes(user), categories: [ CATEGORY ], minQueryLength: 1, order: 2 }
    end

    def self.identity_for_route(path, catalog)
      if (job = path[%r{\A/jobs/([1-9]\d{0,18})\b}, 1])
        view = JOB_VIEWS.find { |candidate| candidate.path(job) == path }
        return Syrus::Host::Navigation.page("core.job.#{view.key}", scope: "job.#{job}") if view
      end
      repo = path[%r{\A/repositories/([1-9]\d{0,18})/}, 1] or return
      return unless catalog.repository_ids.include?(repo.to_i)

      new(catalog).repository_identity(repo, path)
    end

    def repository_identity(id, path)
      repository = repositories([ id ]).first or return
      repository_rows(repository, plugin_tabs: !core_path?("/repositories/#{id}/", path)).find { |row| row.url == path }&.id
    end

    # Folder resolution has already loaded accessible repositories in bulk.
    def repository_tab_ids(repository)
      tab_rows(repository, root_row(repository)).to_h { |row| [ row.url, row.id ] }
    end

    def self.search(query, context)
      needle = Pages.normalize(query)
      needle.empty? ? [] : new(context).search(needle)
    end

    def self.resolve(ids, context)
      return new(context).resolve(ids) unless context.category == "all"

      # Both searches return the same repository identity. All displays the
      # ranked title provider's metadata, Navigation keeps the overview label.
      roots, views = ids.partition { |id| id.start_with?("repository:") }
      new(context).resolve(views) + Titles::Repositories.resolve(roots, context)
    end

    def initialize(context)
      @context = context
      @user = context.user
    end

    def search(needle)
      hits = []
      job_hits(needle, hits)
      repository_hits(needle, hits)
      hits.sort_by { |hit| hit.values_at(:rank, :preference, :order) }
        .map { |hit| { id: hit.fetch(:id), matchKind: hit.fetch(:kind) } }.first(@context.limit)
    end

    def resolve(ids)
      rows = {}
      repository_rows_for(ids, rows)
      job_rows_for(ids, rows)
      ids.filter_map { |id| rows[id] && target(rows[id]) }
    end

    private

    # --- search -------------------------------------------------------------

    def repository_hits(needle, hits)
      repositories = self.repositories
      return if repositories.empty?

      words = needle.split
      prioritized(repositories, words).each do |repository|
        break if out_of_time?

        slug = Pages.normalize(repository.slug)
        qualifiers = words.select { |word| slug.include?(word) }
        remaining = (words - qualifiers).join(" ")
        # A query made only of the repository's own name finds the repository.
        # Anything else is a view, matched on its own names. Plugin tabs are
        # read for every accessible repository, current one and name matches
        # first, so the request deadline cuts off the least relevant ones.
        rows = repository_rows(repository, plugin_tabs: remaining.present?)
        rows.each do |row|
          root = row.id == Syrus::Host::Navigation.repository(repository.id)
          next unless root || remaining.present?

          kind = root ? Pages.match_kind(row, needle) : view_kind(row, remaining)
          next unless kind
          next if row.admin && !administrator?(repository)

          hits << hit(row, kind, repository.id == @context.repository_id)
        end
      end
    end

    def out_of_time? = @context.deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC) <= DEADLINE_MARGIN

    # The current repository first, then name matches, then the rest.
    def prioritized(repositories, words)
      matching = repositories.select { |repo| words.any? { |word| Pages.normalize(repo.slug).include?(word) } }
      current = repositories.select { |repo| repo.id == @context.repository_id }
      (current + matching + repositories).uniq(&:id)
    end

    def view_kind(row, needle)
      names = [ row.title, *row.aliases ].map { |name| Pages.normalize(name) }
      return "exact" if names.include?(needle)
      return "prefix" if names.any? { |name| name.start_with?(needle) }
      return "content" if names.any? { |name| name.include?(needle) }

      own = Pages.normalize([ row.title, *row.aliases, row.description ].compact.join(" "))
      "fuzzy" if needle.split.all? { |word| own.include?(word) }
    end

    def job_hits(needle, hits)
      match = JOB_REFERENCE.match(needle)
      current = @context.page&.then { |page| page[%r{\A/jobs/([1-9]\d*)(?:/|\?|\z)}, 1] }
      ids = [ match && match[1].to_i, current&.to_i ].compact.uniq
      return if ids.empty?

      remaining = needle.sub(JOB_REFERENCE, "").squish
      jobs = visible_jobs(ids)
      jobs.each do |job|
        explicit = match && job.id == match[1].to_i
        # The current page is only a hint: it never adds views to a query
        # that names no view.
        next unless explicit || remaining.present?

        job_rows(job).each do |row|
          kind = remaining.empty? ? "prefix" : view_kind(row, remaining)
          hits << hit(row, kind, explicit) if kind
        end
      end
    end

    def hit(row, kind, preferred)
      { id: row.id, kind:, rank: Pages::KIND_ORDER.fetch(kind), order: row.order, preference: preferred ? 0 : 1 }
    end

    # --- resolution ---------------------------------------------------------

    def repository_rows_for(ids, rows)
      requested = ids.filter_map { |id| repository_id_of(id) }.uniq
      return if requested.empty?

      by_id = repositories(requested).index_by(&:id)
      requested.each do |repository_id|
        repository = by_id[repository_id] or next

        repository_rows(repository, plugin_tabs: ids.any? { |id| tab_repository?(id, repository_id) }).each do |row|
          next unless ids.include?(row.id)
          next if row.admin && !administrator?(repository)

          rows[row.id] = row
        end
      end
    end

    def job_rows_for(ids, rows)
      requested = ids.filter_map { |id| id[/\Apage:core\.job\.[\w-]+:job\.([1-9]\d*)\z/, 1]&.to_i }.uniq
      return if requested.empty?

      visible_jobs(requested).each do |job|
        job_rows(job).each { |row| rows[row.id] = row if ids.include?(row.id) }
      end
    end

    def repository_id_of(id)
      id[/\Arepository:([1-9]\d*)\z/, 1]&.to_i ||
        id[/\Apage:core\.repository(?:_tab|\.[\w-]+)?:repository\.([1-9]\d*)(?:\.[\w.-]+)?\z/, 1]&.to_i
    end

    def tab_repository?(id, repository_id) = id.start_with?("#{TAB_NAMESPACE}:repository.#{repository_id}.")

    # --- rows ---------------------------------------------------------------

    def repositories(ids = nil)
      # Every repository page, core view and tab loads through the repository
      # grant scope, so a global administrator without a direct or team grant
      # cannot open any of them; intersect once for all rows.
      scope = Repository.accessible_to(@user).where(id: @context.repository_ids)
      scope = scope.where(id: ids) if ids
      scope.select(:id, :owner, :name).order(:id).to_a
    end

    def visible_jobs(ids)
      Job.visible_to(@user).where(id: ids).includes(:repository).order(:id).to_a
    end

    # Repository administration in one query for all accessible repositories,
    # the same rule as RepositoryPolicy#admin? (global admin, direct or team grant).
    def administrator?(repository)
      @administered ||= if @user.admin?
        @context.repository_ids.to_set
      else
        RepositoryPolicy::Scope.new(@user, Repository).resolve.where(id: @context.repository_ids).pluck(:id).to_set
      end
      @administered.include?(repository.id)
    end

    def repository_rows(repository, plugin_tabs:)
      root = root_row(repository)
      scope = "repository.#{repository.id}"
      crumbs = root.breadcrumbs + [ repository.slug ]
      views = REPOSITORY_VIEWS.map do |view|
        build(Syrus::Host::Navigation.page("core.repository.#{view.key}", scope:), view.title,
          "/repositories/#{repository.id}#{view.suffix}", view.aliases, view.description, view.icon, crumbs,
          root.id, scope, repository:, admin: view.admin, order: view.order)
      end
      [ root, *views, *(plugin_tabs ? tab_rows(repository, root) : []) ]
    end

    def root_row(repository)
      scope = "repository.#{repository.id}"
      build(Syrus::Host::Navigation.repository(repository.id), repository.slug, "/repositories/#{repository.id}",
        [ repository.name ], I18n.t("navigation.contexts.repository.overview.description"), "repository",
        [ I18n.t("navigation.pages.repositories.title") ], Syrus::Host::Navigation.page("core.repositories"),
        scope, repository:, order: 0)
    end

    # Enabled providers and their plugin names, looked up once per request.
    def tab_providers
      @tab_providers ||= Syrus::Plugin::Surface.contributions(:repo_page_tabs).filter_map do |provider|
        plugin = Syrus::PluginRegistry.plugin_name_for(provider)
        [ provider, plugin ] if plugin
      end
    end

    # Registered `repo_page_tabs`, per repository and user, so enablement and
    # each plugin's own access rules apply exactly as on the repository page.
    def tab_rows(repository, root)
      prefix = "/repositories/#{repository.id}/"
      tab_providers.flat_map do |provider, plugin|
        Repositories::PluginRepoTabsPayload.tabs_from_provider(provider, repository:, user: @user, navigation: true).flat_map do |tab|
          path = tab[:path]
          # The repository page opens a tab only through an exact `paths` entry.
          next [] unless path.is_a?(String) && path.start_with?(prefix) && Target.safe_path?(path) &&
            !core_path?(prefix, path) && tab[:paths].include?(path)

          Array(tab_row(repository, root, plugin, tab))
        end
      end.uniq(&:id)
    end

    # Core repository routes, with or without anything below them. A plugin
    # path never reaches them, so permission checks stay with the core page.
    def core_path?(prefix, path)
      CORE_SEGMENTS.include?(path.delete_prefix(prefix).split(%r{[/?#]}, 2).first)
    end

    def tab_row(repository, root, plugin, tab)
      key = PluginPages.qualified(plugin, tab[:id])
      scope = "repository.#{repository.id}.#{key}"
      return unless PART.match?(scope)

      title = (tab[:label_key] && FrontendText.t(tab[:label_key], plugin:)) || tab[:label].presence or return
      meta = tab.fetch(:navigation, {})
      aliases = Array(meta[:aliasKeys]).filter_map { |ref| FrontendText.t(ref, plugin:) }
      description = meta[:descriptionKey] && FrontendText.t(meta[:descriptionKey], plugin:)
      row = build(Syrus::Host::Navigation.page("core.repository_tab", scope:), title, tab[:path], aliases, description,
        meta[:icon] || "repository", root.breadcrumbs + [ repository.slug ], root.id, scope, repository:,
        order: 100 + tab[:order].to_i)
      [ row, *child_rows(repository, row, plugin, meta, key, tab[:paths]) ]
    end

    # A tab's validated `navigation.children` are nested views under the tab.
    # A child opens only when the tab itself declares its path in `paths`;
    # otherwise the page would be unavailable or belong to another tab.
    def child_rows(repository, parent, plugin, meta, key, paths)
      Array(meta[:children]).filter_map do |child|
        scope = "repository.#{repository.id}.#{key}.#{child[:id]}"
        title = FrontendText.t(child[:labelKey], plugin:)
        path = child[:path]
        # Core pages (settings included) keep their own permission checks and
        # are never reachable through a plugin's nested view.
        next unless title && path.is_a?(String) && paths.include?(path) && path.start_with?("/repositories/#{repository.id}/") &&
          Target.safe_path?(path) && !core_path?("/repositories/#{repository.id}/", path) && path != parent.url && PART.match?(scope)

        aliases = Array(child[:aliasKeys]).filter_map { |ref| FrontendText.t(ref, plugin:) }
        description = child[:descriptionKey] && FrontendText.t(child[:descriptionKey], plugin:)
        build(Syrus::Host::Navigation.page("core.repository_tab", scope:), title, child[:path], aliases, description,
          child[:icon] || parent.icon, parent.breadcrumbs + [ parent.title ], parent.id, scope, repository:,
          order: parent.order + 1 + child[:order].to_i)
      end
    end

    def job_rows(job)
      scope = "job.#{job.id}"
      crumbs = [ job.repository.slug, job.slug ]
      JOB_VIEWS.reject { |view| view.investigation_hidden && job.investigation? }.each_with_index.map do |view, index|
        build(Syrus::Host::Navigation.page("core.job.#{view.key}", scope:), view.title, view.path(job.id), view.aliases,
          view.description, "job", crumbs, nil, scope, repository: job.repository, subtitle: job.title, slug: job.slug,
          order: 200 + index)
      end
    end

    def build(id, title, url, aliases, description, icon, breadcrumbs, parent_id, scope, repository:, order:,
      admin: false, subtitle: nil, slug: nil)
      # Parents are not searchable text of their children: a repository name
      # must not match every one of its pages.
      haystack = Pages.normalize([ title, *aliases ].join(" "))
      Row.new(id:, title:, url:, aliases:, description: description.presence, icon:, breadcrumbs:, parent_id:, scope:,
        subtitle:, slug:, repository:, admin:, order:, haystack:)
    end

    def target(row)
      { id: row.id, title: row.title, url: row.url, category: CATEGORY, icon: row.icon, scope: row.scope,
        aliases: row.aliases, description: row.description, parentId: row.parent_id, breadcrumbs: row.breadcrumbs,
        subtitle: row.subtitle, slug: row.slug, repository: row.repository.slug,
        repositoryId: (row.repository.id if @context.repository_ids.include?(row.repository.id)) }.compact
    end
  end
end
