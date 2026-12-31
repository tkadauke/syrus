module Navigation
  # Core owner of smart folder destinations: the built-in folders of every
  # subject the user can open (Jobs, Epics, Workflows, repositories, admin
  # users, queue, processes and plugin subjects) and the user's own folders.
  # They are discoverable from any page, whichever sidebar parent is active.
  #
  # Navigation only: no counts, no dashboard payloads and no folder actions.
  # A folder is offered only while the page that lists its subject is
  # available to the user, so disabling a plugin or lacking the admin role
  # withdraws it. Personal folders belong to their owner; another user's
  # identity never resolves.
  #
  # Most subjects list on one page and use the `global` scope. A subject whose
  # registered path takes a repository (the SDLC pipeline) lists inside a
  # repository's tab instead; its folders carry a `repository.<id>` scope and
  # are offered only for repositories the user may open and whose tab the
  # plugin currently offers them. Built-in rows are created on first need, so
  # a subject whose list was never opened is navigable too.
  class SmartFolders
    CATEGORY = "navigation".freeze
    # Upper bound on personal folders returned for one search, which keeps the
    # bootstrap descriptor and every request's queries independent of how many
    # folders someone saved. Resolution fetches requested identities directly,
    # so a saved folder is never lost to this cap.
    PERSONAL_LIMIT = 100
    # Repositories considered per search for repository-scoped subjects when
    # the page the user is on names none.
    SCOPED_REPOSITORY_LIMIT = 20

    # Core subjects open on the core page that lists them.
    CORE_PAGES = {
      "job" => "dashboard.jobs",
      "epic" => "dashboard.epics",
      "workflow" => "dashboard.workflows",
      "repository" => "repositories",
      "admin_user" => "admin_users",
      "admin_queue" => "admin_queue",
      "spawned_process" => "admin_processes"
    }.freeze

    ID = /\Afolder:([A-Za-z0-9_.-]{1,80}):(global|repository\.[0-9]{1,18}):(builtin|personal):([A-Za-z0-9_.-]{1,80})\z/

    # `page` is the destination that lists the subject; `plugin` is nil for
    # core. A scoped subject's `path` is a template with a repository
    # placeholder and its `page_path` is the repositories page.
    # A subject may have a global destination and a repository-scoped one
    # (Agent Insights lists in the admin area and in a repository tab), so
    # destinations are keyed by `key`, not by name.
    Subject = Data.define(:name, :path, :page_path, :plugin, :scoped) do
      def key = scoped ? "#{name}@repository" : name
    end
    Folder = Data.define(:id, :subject, :destination, :kind, :key, :name, :url, :order, :repository, :tab_title)

    # Shares core page metadata's allowance: authorization reads every enabled
    # plugin's page registrations, exactly as Navigation::Pages does.
    def self.core_metadata? = true

    # Changes whenever one of the user's folders is created, renamed, edited or
    # deleted, so a stale client scope is rejected and the client refreshes.
    # Built-in folders change the descriptor's routes instead, and reconciling
    # them while the catalog is built must not change this version.
    def self.access_version(user)
      Digest::SHA256.hexdigest(SmartFolder.user_defined.where(user_id: user.id)
        .pick(Arel.sql("COUNT(*), MAX(updated_at), MAX(id), SUM(id)")).to_json)
    end

    def self.navigation_for(user)
      subjects = subjects_for(user)
      { key: "folders", owns: subject_names(subjects).map { |name| "folder:#{name}" }, routes: routes(user, subjects),
        categories: [ CATEGORY ], minQueryLength: 1, order: 1 }
    end

    # Without a user nothing is authorized, so nothing is declared.
    def self.navigation = { key: "folders", owns: [], routes: [], categories: [ CATEGORY ], minQueryLength: 1, order: 1 }

    def self.search(query, context)
      needle = Pages.normalize(query)
      return [] if needle.empty?

      user = context.user
      subjects = subjects_for(user)
      parents = parent_rows(user, subjects)
      personal = personal_candidates(user, subjects, needle)
      # Tab providers run per repository (some count badges), so they only run
      # once a scoped folder's own name can answer the query.
      repositories = scoped_candidate?(subjects, personal, needle) ? search_repositories(subjects, context, needle) : []
      access = scoped_access(subjects, user, repositories)
      page = context.page&.split("?")&.first
      hits = folders(subjects, access, personal).filter_map do |folder|
        parent = parent_for(folder, subjects, parents)
        kind = parent && match_kind(folder, parent, needle)
        next unless kind

        on_page = page && (folder.url.split("?").first == page || subjects.fetch(folder.destination).page_path == page)
        hinted = on_page ? 0 : 1
        [ [ Pages::KIND_ORDER.fetch(kind), hinted, folder.order ], { id: folder.id, matchKind: kind } ]
      end
      hits.sort_by(&:first).map(&:last)
    end

    def self.resolve(ids, context)
      requested = ids.grep(String).filter_map { |id| (match = ID.match(id)) && [ id, match ] }.to_h
      return [] if requested.empty?

      user = context.user
      subjects = subjects_for(user)
      parents = parent_rows(user, subjects)
      repository_ids = requested.values.filter_map { |match| match[2].delete_prefix("repository.").to_i if match[2] != "global" }
      allowed = context.repository_ids & repository_ids.uniq
      access = scoped_access(subjects, user, Repository.where(id: allowed).to_a)
      personal = requested_personal(user, subjects, requested.values)
      by_id = folders(subjects, access, personal).index_by(&:id)
      ids.filter_map do |id|
        folder = requested.key?(id) && by_id[id]
        parent = folder && parent_for(folder, subjects, parents)
        parent && row(folder, parent)
      end
    end

    # Destinations whose listing page the user may open right now, keyed by
    # `Subject#key`. A plugin subject yields a global destination, a
    # repository-scoped one, or both.
    def self.subjects_for(user)
      core = CorePages.visible_to(user).index_by(&:key)
      pages = nil
      repositories = nil
      SmartFolder.subject_types.each_with_object({}) do |name, subjects|
        if (key = CORE_PAGES[name])
          definition = core[key] or next
          subjects[name] = Subject.new(name:, path: definition.path, page_path: definition.path, plugin: nil, scoped: false)
          next
        end

        if (template = scoped_template(name))
          # Listed inside a repository: offered while the user has one to open.
          repositories = (user.admin? ? Repository.exists? : Repository.accessible_to(user).exists?) if repositories.nil?
          if repositories
            scoped = Subject.new(name:, path: template, page_path: core["repositories"]&.path.to_s, plugin: nil, scoped: true)
            subjects[scoped.key] = scoped
          end
        end

        base = plugin_base_path(name) or next
        # A subject that lists on a core page is that page's own, not a plugin's.
        next if core.values.any? { |definition| definition.path == base }

        page = (pages ||= PluginPages.all).find { |candidate| candidate.paths.include?(base) }
        next unless page && PluginPages.authorized?(page, user, base)

        subjects[name] = Subject.new(name:, path: base, page_path: page.path, plugin: page.plugin, scoped: false)
      end
    end

    def self.subject_names(subjects) = subjects.values.map(&:name).uniq

    def self.destinations(subjects, name) = subjects.values.select { |subject| subject.name == name }

    def self.plugin_base_path(name)
      path = SmartFolder.navigation_path_for_subject(name)
      path = path.to_s.split("?").first
      path if Target.safe_path?(path)
    rescue StandardError
      nil
    end

    # A subject whose registered path takes a repository lists under that
    # repository, e.g. "/repositories/:id/plugin/sdlc-pipeline".
    def self.scoped_template(name)
      path = SmartFolder.navigation_path_for_subject(name, repository_id: ":id").to_s.split("?").first
      path if path && path.split("/").include?(":id") && Target.safe_template?(path)
    rescue StandardError
      nil
    end

    # The current repository, repositories the query names ("pipeline
    # acme/api") wherever they sit in the list, then the first few others.
    def self.search_repositories(subjects, context, needle)
      return [] unless subjects.each_value.any?(&:scoped)

      ids = context.repository_ids
      # Most query words matched first, so a full "owner/name" outranks
      # repositories sharing only the owner.
      words = needle.split.select { |word| word.length > 1 }
      named = Repository.where(id: ids).to_a.filter_map do |repository|
        slug = Pages.normalize(repository.slug)
        matched = words.count { |word| slug.include?(word) }
        [ -matched, repository.id ] if matched.positive?
      end.sort.first(SCOPED_REPOSITORY_LIMIT).map(&:last)
      picked = ([ context.repository_id ].compact + named + ids).uniq.first(SCOPED_REPOSITORY_LIMIT)
      Repository.where(id: picked).order(:id).to_a
    end

    def self.scoped_candidate?(subjects, personal, needle)
      scoped = subjects.values.select(&:scoped)
      return false if scoped.empty?

      words = needle.split
      scoped.any? do |subject|
        SmartFolder.builtins_for_subject(subject.name).any? do |definition|
          own = Pages.normalize(FrontendText.t("nav:smart_folder.names.#{definition.fetch(:key)}", plugin: subject.plugin) || definition.fetch(:name)).split
          words.intersect?(own)
        end
      end || personal.any? { |row| scoped.any? { |subject| subject.name == row.subject_type } }
    end

    # `{ [subject, repository id] => tab title }` for repositories whose tab for
    # a scoped subject the plugin currently offers this user. The tab provider
    # decides, exactly as the repository page does.
    def self.scoped_access(subjects, user, repositories)
      scoped = subjects.values.select(&:scoped)
      return {} if scoped.empty? || repositories.empty?

      repositories.each_with_object({}) do |repository, access|
        tabs = Repositories::PluginRepoTabsPayload.plugin_tabs_for(repository:, user:)
        scoped.each do |subject|
          path = subject.path.sub(":id", repository.id.to_s)
          tab = tabs.find { |candidate| Array(candidate[:paths]).include?(path) } or next
          access[[ subject.name, repository.id ]] = { repository:, title: tab[:label].to_s }
        end
      end
    end

    # Built-in rows by definition, then the user's own folders. A fixed number
    # of queries however many folders exist.
    def self.folders(subjects, access, personal)
      return [] if subjects.empty?

      rows = builtin_rows(subject_names(subjects))
      order = 0
      built_in = subjects.values.flat_map do |subject|
        SmartFolder.builtins_for_subject(subject.name).flat_map do |definition|
          row = rows[[ subject.name, definition.fetch(:name) ]] or next []
          scopes(subject, access).filter_map do |scope|
            build(subject, scope, "builtin", definition.fetch(:key).to_s, row, definition.fetch(:name), order += 1)
          end
        end
      end
      owned = personal.flat_map do |row|
        destinations(subjects, row.subject_type).flat_map do |subject|
          scopes(subject, access).filter_map { |scope| build(subject, scope, "personal", row.id.to_s, row, row.name, order += 1) }
        end
      end
      built_in + owned
    end

    # Global subjects have one scope; scoped ones one per authorized repository.
    def self.scopes(subject, access)
      return [ nil ] unless subject.scoped

      access.filter_map { |(name, _id), entry| entry if name == subject.name }
    end

    # The newest row wins when a reconcile race left duplicates. A subject whose
    # rows were never materialized is reconciled here, so it is navigable before
    # its list is first opened; a warm read writes nothing.
    def self.builtin_rows(names)
      rows = SmartFolder.builtin.where(user_id: nil, subject_type: names).order(:id).index_by { |row| [ row.subject_type, row.name ] }
      missing = names.select do |name|
        SmartFolder.builtins_for_subject(name).any? { |definition| !rows.key?([ name, definition.fetch(:name) ]) }
      end
      return rows if missing.empty?

      missing.each { |name| SmartFolder.ensure_builtins_for_subject!(name) }
      SmartFolder.builtin.where(user_id: nil, subject_type: names).order(:id).index_by { |row| [ row.subject_type, row.name ] }
    end

    # Own folders whose name can match the query, at most PERSONAL_LIMIT.
    # Matching happens in the database so folders beyond any fixed page of the
    # user's list remain findable.
    def self.personal_candidates(user, subjects, needle)
      return [] if subjects.empty?

      table = SmartFolder.arel_table
      likes = needle.split.uniq.first(6).map do |word|
        table[:name].matches("%#{SmartFolder.sanitize_sql_like(word)}%", "\\")
      end
      scope = SmartFolder.user_defined.where(user_id: user.id, subject_type: subject_names(subjects))
      # Names equal to the whole query come first, so they survive the cap
      # however many looser matches precede them.
      exact = scope.where(table[:name].lower.eq(needle)).order(:id).limit(PERSONAL_LIMIT).to_a
      loose = scope.where(likes.reduce(:or)).where.not(id: exact.map(&:id))
        .order(:subject_type, :position, :id).limit(PERSONAL_LIMIT - exact.size).to_a
      exact + loose
    end

    # Exactly the requested own folders, in one query.
    def self.requested_personal(user, subjects, matches)
      ids = matches.filter_map { |match| match[4].to_i if match[3] == "personal" && match[4].match?(/\A[0-9]{1,18}\z/) }.uniq
      return [] if ids.empty? || subjects.empty?

      SmartFolder.user_defined.where(id: ids, user_id: user.id, subject_type: subject_names(subjects)).to_a
    end

    def self.build(subject, scope, kind, key, row, name, order)
      repository = scope && scope[:repository]
      token = repository ? "repository.#{repository.id}" : "global"
      id = if kind == "builtin"
        Syrus::Host::Navigation.folder(subject.name, key, scope: token)
      else
        Syrus::Host::Navigation.personal_folder(subject.name, key, scope: token)
      end
      url = folder_url(subject, row.id, repository) or return
      # Built-in names are localized like the sidebar does; a missing
      # translation keeps the registered name.
      name = FrontendText.t("nav:smart_folder.names.#{key}", plugin: subject.plugin) || name if kind == "builtin"
      Folder.new(id:, subject: subject.name, destination: subject.key, kind:, key:, name:, url:, order:, repository:, tab_title: scope && scope[:title])
    end

    def self.folder_url(subject, record_id, repository)
      if subject.scoped
        url = SmartFolder.navigation_path_for_subject(subject.name, repository_id: repository.id, smart_folder_id: record_id).to_s
        url if url.split("?").first == subject.path.sub(":id", repository.id.to_s) && Target.safe_path?(url)
      elsif subject.plugin
        url = SmartFolder.navigation_path_for_subject(subject.name, smart_folder_id: record_id).to_s
        url if url.split("?").first == subject.path && Target.safe_path?(url)
      else
        "#{subject.path}?smart_folder_id=#{record_id}"
      end
    rescue StandardError
      nil
    end

    # What the descriptor lets the client open: concrete URLs for global
    # subjects and one template per folder row for repository-scoped ones
    # (the repository itself is checked on every request). Every own folder is
    # listed, by id only, so none is dropped however many were saved; search
    # and resolution stay bounded because they never read this list.
    def self.routes(user, subjects)
      return [] if subjects.empty?

      pairs = builtin_rows(subject_names(subjects)).values.map { |row| [ row.subject_type, row.id ] } +
        SmartFolder.user_defined.where(user_id: user.id, subject_type: subject_names(subjects)).order(:id).pluck(:subject_type, :id)
      pairs.flat_map do |subject_type, id|
        destinations(subjects, subject_type).filter_map do |subject|
          next folder_url(subject, id, nil) unless subject.scoped

          template = SmartFolder.navigation_path_for_subject(subject.name, repository_id: ":id", smart_folder_id: id).to_s
          template if template.split("?").first == subject.path && Target.safe_template?(template)
        rescue StandardError
          nil
        end
      end.uniq
    end

    # The listing page each subject's folders sit under, for titles and breadcrumbs.
    def self.parent_rows(user, subjects)
      rows = Pages.rows(user).index_by(&:url)
      subjects.transform_values { |subject| rows[subject.page_path] }.compact
    end

    # A scoped folder sits under its repository, named for the plugin's tab.
    def self.parent_for(folder, subjects, parents)
      parent = parents[folder.destination]
      return parent unless parent && subjects.fetch(folder.destination).scoped

      parent.with(title: folder.tab_title.presence || parent.title,
        breadcrumbs: [ *parent.breadcrumbs, parent.title, folder.repository.slug ].uniq)
    end

    # The name alone, or qualified with its page: "blocked jobs", "jobs blocked".
    def self.names(folder, parent)
      [ folder.name, "#{parent.title} #{folder.name}", "#{folder.name} #{parent.title}" ]
    end

    # The folder's own name must match: a query for a page alone ("jobs") is the
    # page's business, and an unrelated subject's folder never answers for it.
    def self.match_kind(folder, parent, needle)
      own = Pages.normalize(folder.name).split
      words = needle.split
      return unless words.intersect?(own) || Pages.normalize(folder.name).include?(needle)

      names = names(folder, parent).map { |name| Pages.normalize(name) }
      return "exact" if names.include?(needle)
      return "prefix" if names.any? { |name| name.start_with?(needle) }
      return "content" if names.any? { |name| name.include?(needle) }

      haystack = Pages.normalize([ *names, *parent.breadcrumbs ].join(" "))
      "fuzzy" if words.all? { |word| haystack.include?(word) }
    end

    def self.row(folder, parent)
      crumbs = (parent.breadcrumbs - [ Pages.group_label("plugin") ] + [ parent.title ]).uniq
      aliases = names(folder, parent).drop(1)
      { id: folder.id, title: folder.name, url: folder.url, category: CATEGORY, aliases:,
        description: I18n.t("navigation.folders.#{folder.kind}", page: parent.title), icon: "folder",
        breadcrumbs: crumbs, parentId: parent.id, repositoryId: folder.repository&.id }.compact
    end
  end
end
