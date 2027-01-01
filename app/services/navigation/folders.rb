module Navigation
  class Folders
    CORE = {
      "job" => "dashboard.jobs", "epic" => "dashboard.epics", "workflow" => "dashboard.workflows",
      "repository" => "repositories", "admin_user" => "admin_users", "admin_queue" => "admin_queue",
      "spawned_process" => "admin_processes"
    }.freeze
    # The queue root lists claimed jobs. Failure presets need the failed
    # executions tab even when opened from outside the queue.
    BUILTIN_PAGES = {
      "admin_queue" => { "failed_today" => "admin_queue_failed", "failed_this_hour" => "admin_queue_failed" }
    }.freeze

    Parent = Data.define(:subject, :path, :breadcrumbs, :id, :plugin) do
      def scoped? = path.include?("/:id/")

      def builtin_paths
        BUILTIN_PAGES.fetch(subject, {}).transform_values { |key| CorePages.by_key.fetch(key).path }
      end
    end

    Folder = Data.define(:parent, :key, :title, :builtin_name) do
      def id(scope)
        if builtin_name
          Syrus::Host::Navigation.folder(parent.subject, key, scope:)
        else
          Syrus::Host::Navigation.personal_folder(parent.subject, key, scope:)
        end
      end

      def target(repo, record_id, tabs)
        scope = repo ? "repo.#{repo.id}" : "global"
        destination = builtin_name ? parent.builtin_paths.fetch(key, parent.path) : parent.path
        path = destination.sub(":id", repo&.id.to_s)
        parent_id = repo ? tabs[repo][path] : parent.id
        return unless parent_id

        { id: id(scope), title:, category: "navigation", icon: "folder", scope:,
          url: "#{path}?smart_folder_id=#{record_id}", parentId: parent_id,
          breadcrumbs: [ repo&.slug, *parent.breadcrumbs ].compact, repository: repo&.slug, repositoryId: repo&.id }.compact
      end
    end

    def self.navigation_for(user, pages: PluginPages.all)
      parents = parents_for(user, pages)
      paths = parents.flat_map { |parent| [ parent.path, *parent.builtin_paths.values ] }
      { key: "folders", categories: [ "navigation" ], order: 1, minQueryLength: 1,
        owns: parents.map { |parent| "folder:#{parent.subject}" }.uniq,
        routes: paths.uniq.map { |path| "#{path}?smart_folder_id=:folder_id" } }
    end

    def self.parents_for(user, plugin_pages = PluginPages.all)
      visible = CorePages.visible_to(user).index_by(&:key)
      parents = CORE.filter_map do |subject, key|
        page = visible[key] or next
        root = page.admin? ? Pages.group_label("admin") : visible[page.parent]&.title
        Parent.new(subject, page.path, [ root, page.title ].compact, page.id, nil)
      end

      pages = plugin_pages.index_by(&:path)
      SmartFolder.registered_subjects.each do |subject, definition|
        options = definition.fetch(:navigation)
        path = options.fetch(:global_path) { global_path(definition[:path]) }
        page = pages[path]
        if page && (!options[:plugin] || page.plugin == options[:plugin]) && PluginPages.authorized?(page, user)
          root = page.admin ? Pages.group_label("admin") : nil
          parents << Parent.new(subject, path, [ root, Pages.title_for(page) ].compact, PluginPages.id(page), page.plugin)
        end
        repository_path = options[:repository_path]
        next unless repository_path&.match?(%r{\A/repositories/:id/plugin/[\w-]+\z})

        label = FrontendText.t(options[:label_key], plugin: options[:plugin]) || definition[:label]
        parents << Parent.new(subject, repository_path, [ label ], nil, options[:plugin])
      end
      parents
    end

    # Ask the registered builder for the same URL shape the sidebar opens.
    # A subject requiring extra context has no implicit global destination.
    def self.global_path(builder)
      return unless builder.respond_to?(:call)

      url = builder.call(smart_folder_id: 1)
      url.delete_suffix("?smart_folder_id=1") if url.is_a?(String) && url.end_with?("?smart_folder_id=1")
    rescue ArgumentError
      nil
    end

    def self.search(query, context)
      needle = Pages.normalize(query)
      return [] if needle.empty?

      new(context).search(needle)
    end

    def self.resolve(ids, context) = new(context).resolve(ids)

    def initialize(context)
      @context = context
      @parents = self.class.parents_for(context.user)
      @definitions = SmartFolder.builtins_by_subject
    end

    def search(needle)
      # Match the title and parent once per folder. Only remaining qualifier
      # words need to search repository slugs. Bound each rank before merging.
      buckets = Pages::KIND_ORDER.keys.index_with { [] }
      words = needle.split
      slugs = {}
      each_folder do |folder, repos|
        name = Pages.normalize(folder.title)
        parent = Pages.normalize(folder.parent.breadcrumbs.join(" "))
        # A complete title with explicit qualifiers beats a longer partial
        # title, even when the result limit leaves room for only one folder.
        qualifiers = if needle.start_with?("#{name} ")
          needle.delete_prefix("#{name} ").split
        elsif needle.end_with?(" #{name}")
          needle.delete_suffix(" #{name}").split
        end
        terms = qualifiers || words.reject { |word| name.include?(word) }
        remaining = terms.reject { |word| parent.include?(word) }
        kind = if name == needle || qualifiers
          "exact"
        elsif name.start_with?(needle)
          "prefix"
        elsif name.include?(needle)
          "content"
        else
          "fuzzy"
        end
        hits = buckets.fetch(kind)
        repos.each do |repo|
          break if hits.size >= @context.limit
          if remaining.any?
            next unless repo
            slug = slugs[repo.id] ||= Pages.normalize(repo.slug)
            next unless remaining.all? { |word| slug.include?(word) }
          end
          hits << { id: folder.id(repo ? "repo.#{repo.id}" : "global"), matchKind: kind }
        end
      end
      buckets.values.flatten.first(@context.limit)
    end

    def resolve(ids)
      requested = ids.to_set
      rows = {}
      each_folder(ids) do |folder, repos|
        repos.each do |repo|
          id = folder.id(repo ? "repo.#{repo.id}" : "global")
          rows[id] = [ folder, repo ] if requested.include?(id)
        end
      end
      keys = rows.values.filter_map { |folder, _| [ folder.parent.subject, folder.builtin_name ] if folder.builtin_name }
      records = builtin_ids(keys)
      contexts = Contexts.new(@context)
      tabs = Hash.new { |cache, repo| cache[repo] = contexts.repository_tab_ids(repo) }
      ids.filter_map do |id|
        folder, repo = rows[id]
        next unless folder
        record_id = folder.builtin_name ? records[[ folder.parent.subject, folder.builtin_name ]] : folder.key
        folder.target(repo, record_id, tabs) if record_id
      end
    end

    private

    # Folder URLs use database ids. A newly installed subject may never have
    # been opened. Reconcile only missing, requested built-ins on that cold path.
    def builtin_ids(keys)
      return {} if keys.empty?

      relation = SmartFolder.builtin.where(user_id: nil, subject_type: keys.map(&:first).uniq)
      load_ids = -> { relation.order(:id).pluck(:subject_type, :name, :id).to_h { |subject, name, id| [ [ subject, name ], id ] } }
      records = load_ids.call
      missing = keys.uniq - records.keys
      missing.group_by(&:first).each do |subject, pairs|
        SmartFolder.materialize_missing_builtins!(subject, pairs.map(&:last))
      end
      missing.empty? ? records : load_ids.call
    end

    def each_folder(ids = nil)
      parts = ids&.map { |id| id.split(":") }
      parents = parts ? @parents.select { |parent| parts.any? { |p| p[1] == parent.subject } } : @parents
      personal = @context.user.smart_folders.user_defined.where(subject_type: parents.map(&:subject))
      personal = personal.where(id: parts.filter_map { |p| p[4] if p[3] == "personal" }) if parts
      saved = personal.order(:position, :id).pluck(:subject_type, :id, :name).group_by(&:first)
      repos = repositories(parts) if parents.any?(&:scoped?)

      parents.each do |parent|
        subject = parent.subject
        scopes = parent.scoped? ? repos : [ nil ]
        next if scopes.empty?

        @definitions.fetch(subject, []).each do |definition|
          key = definition.fetch(:key)
          name = definition.fetch(:name)
          yield Folder.new(parent, key, localized(parent, key) || name, name), scopes
        end
        saved[subject].to_a.each do |_, id, title|
          return if @context.cancelled?
          yield Folder.new(parent, id, title, nil), scopes
        end
      end
    end

    def repositories(parts)
      scope = Repository.accessible_to(@context.user).where(id: @context.repository_ids)
      scope = scope.where(id: parts.filter_map { |p| p[2][/\Arepo\.(\d+)\z/, 1] }) if parts
      scope.select(:id, :owner, :name).order(:id).to_a
    end

    def localized(parent, key)
      if parent.plugin
        FrontendText.t("#{parent.plugin}:smart_folder_#{key}", plugin: parent.plugin)
      else
        FrontendText.t("nav:smart_folder.names.#{key}") || FrontendText.t("nav:smart_folder_names.#{key}")
      end
    end
  end
end
