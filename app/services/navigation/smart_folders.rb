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
  # identity never resolves. Folders carry no repository binding, so only the
  # unscoped (`global`) identity exists; a scoped one is never resolved.
  class SmartFolders
    CATEGORY = "navigation".freeze
    SCOPE = "global".freeze
    # Upper bound on personal folders offered per user, which keeps the
    # bootstrap descriptor and every request's queries independent of how many
    # folders someone saved.
    PERSONAL_LIMIT = 100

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

    ID = /\Afolder:([A-Za-z0-9_.-]{1,80}):#{SCOPE}:(builtin|personal):([A-Za-z0-9_.-]{1,80})\z/

    # `page` is the destination that lists the subject; `plugin` is nil for core.
    Subject = Data.define(:name, :path, :page_path, :plugin)
    Folder = Data.define(:id, :subject, :kind, :key, :name, :url, :order)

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
      { key: "folders", owns: subjects.keys.map { |name| "folder:#{name}" }, routes: folders(user, subjects).map(&:url),
        categories: [ CATEGORY ], minQueryLength: 1, order: 1 }
    end

    # Without a user nothing is authorized, so nothing is declared.
    def self.navigation = { key: "folders", owns: [], routes: [], categories: [ CATEGORY ], minQueryLength: 1, order: 1 }

    def self.search(query, context)
      needle = Pages.normalize(query)
      return [] if needle.empty?

      subjects = subjects_for(context.user)
      parents = parent_rows(context.user, subjects)
      page = context.page&.split("?")&.first
      hits = folders(context.user, subjects).filter_map do |folder|
        parent = parents[folder.subject]
        kind = parent && match_kind(folder, parent, needle)
        next unless kind

        hinted = page && subjects.fetch(folder.subject).page_path == page ? 0 : 1
        [ [ Pages::KIND_ORDER.fetch(kind), hinted, folder.order ], { id: folder.id, matchKind: kind } ]
      end
      hits.sort_by(&:first).map(&:last)
    end

    def self.resolve(ids, context)
      wanted = ids.grep(String).filter_map { |id| ID.match(id) && id }.to_set
      return [] if wanted.empty?

      subjects = subjects_for(context.user)
      parents = parent_rows(context.user, subjects)
      by_id = folders(context.user, subjects).index_by(&:id)
      ids.filter_map do |id|
        folder = wanted.include?(id) && by_id[id]
        parent = folder && parents[folder.subject]
        parent && row(folder, parent)
      end
    end

    # Subjects whose listing page the user may open right now, keyed by name.
    def self.subjects_for(user)
      core = CorePages.visible_to(user).index_by(&:key)
      pages = nil
      SmartFolder.subject_types.each_with_object({}) do |name, subjects|
        if (key = CORE_PAGES[name])
          definition = core[key] or next
          subjects[name] = Subject.new(name:, path: definition.path, page_path: definition.path, plugin: nil)
        else
          base = plugin_base_path(name) or next
          # A subject that lists on a core page is that page's own, not a plugin's.
          next if core.values.any? { |definition| definition.path == base }

          page = (pages ||= PluginPages.all).find { |candidate| candidate.paths.include?(base) }
          next unless page && PluginPages.authorized?(page, user, base)

          subjects[name] = Subject.new(name:, path: base, page_path: page.path, plugin: page.plugin)
        end
      end
    end

    def self.plugin_base_path(name)
      path = SmartFolder.path_for_subject(name)
      path = path.to_s.split("?").first
      path if Target.safe_path?(path)
    rescue StandardError
      nil
    end

    # Built-in rows by definition, then the user's own folders. A fixed number
    # of queries however many folders exist.
    def self.folders(user, subjects)
      return [] if subjects.empty?

      definitions = subjects.keys.index_with { |name| SmartFolder.builtins_for_subject(name) }
      rows = builtin_rows(subjects.keys)
      order = 0
      built_in = definitions.flat_map do |name, list|
        list.filter_map do |definition|
          row = rows[[ name, definition.fetch(:name) ]] or next
          build(subjects.fetch(name), "builtin", definition.fetch(:key).to_s, row, definition.fetch(:name), order += 1)
        end
      end
      personal = SmartFolder.user_defined.where(user_id: user.id, subject_type: subjects.keys)
        .order(:subject_type, :position, :id).limit(PERSONAL_LIMIT).filter_map do |row|
        build(subjects.fetch(row.subject_type), "personal", row.id.to_s, row, row.name, order += 1)
      end
      built_in + personal
    end

    # The newest row wins when a reconcile race left duplicates. Rows are
    # materialized when a subject's folder list is first opened, never from a
    # read-only navigation request, so a never-opened subject offers none yet.
    def self.builtin_rows(names)
      SmartFolder.builtin.where(user_id: nil, subject_type: names).order(:id).index_by { |row| [ row.subject_type, row.name ] }
    end

    def self.build(subject, kind, key, row, name, order)
      id = kind == "builtin" ? Syrus::Host::Navigation.folder(subject.name, key) : Syrus::Host::Navigation.personal_folder(subject.name, key)
      url = folder_url(subject, row.id) or return
      # Built-in names are localized like the sidebar does; a missing
      # translation keeps the registered name.
      name = FrontendText.t("nav:smart_folder.names.#{key}", plugin: subject.plugin) || name if kind == "builtin"
      Folder.new(id:, subject: subject.name, kind:, key:, name:, url:, order:)
    end

    def self.folder_url(subject, record_id)
      if subject.plugin
        url = SmartFolder.path_for_subject(subject.name, smart_folder_id: record_id).to_s
        url if url.split("?").first == subject.path && Target.safe_path?(url)
      else
        "#{subject.path}?smart_folder_id=#{record_id}"
      end
    rescue StandardError
      nil
    end

    # The listing page each subject's folders sit under, for titles and breadcrumbs.
    def self.parent_rows(user, subjects)
      rows = Pages.rows(user).index_by(&:url)
      subjects.transform_values { |subject| rows[subject.page_path] }.compact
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
        breadcrumbs: crumbs, parentId: parent.id }
    end
  end
end
