module Navigation
  # Core owner of every page destination: core pages, settings, admin and the
  # sidebar, settings and admin pages enabled plugins declare. It holds no
  # per-user state and never returns records, actions or redirects.
  class Pages
    CATEGORY = "navigation".freeze
    Row = Data.define(:id, :title, :url, :aliases, :description, :icon, :breadcrumbs, :parent_id, :order, :haystack)

    # Namespaces and routes are what the signed-in user may open, never the
    # full inventory: the descriptor is part of the bootstrap payload.
    def self.navigation_for(user, pages: PluginPages.all)
      core = CorePages.visible_to(user)
      plugin = pages.select { |page| PluginPages.authorized?(page, user) }.reject { |page| core.any? { |d| d.path == page.path } }.uniq(&:path)
      owns = core.map { |definition| namespace(definition.id) }
      identities = core.to_h { |definition| [ definition.path, definition.id ] }
      plugin.each { |page| identities[page.path] = PluginPages.id(page) }
      owns << "page:core.plugin" if plugin.any?
      if profile_available?(user, pages)
        owns << namespace(Syrus::Host::Navigation.page("core.#{CorePages::PROFILE_KEY}"))
        identities["/profiles/#{user.id}"] = Syrus::Host::Navigation.page("core.#{CorePages::PROFILE_KEY}")
      end
      { key: "pages", owns: owns.uniq, routes: identities.keys, pageIds: identities, categories: [ CATEGORY ], minQueryLength: 1, order: 0 }
    end

    # Without a user nothing is authorized, so nothing is declared.
    def self.navigation = { key: "pages", owns: [], routes: [], categories: [ CATEGORY ], minQueryLength: 1, order: 0 }

    def self.namespace(id) = id.split(":", 3).first(2).join(":")

    def self.search(query, context)
      needle = normalize(query)
      return [] if needle.empty?

      hits = rows(context.user).each_with_index.filter_map do |row, index|
        kind = match_kind(row, needle)
        [ KIND_ORDER.fetch(kind), index, { id: row.id, matchKind: kind } ] if kind
      end
      hits.sort_by { |rank, index, _hit| [ rank, index ] }.map(&:last)
    end

    def self.resolve(ids, context)
      by_id = rows(context.user).index_by(&:id)
      ids.filter_map do |id|
        row = by_id[id] or next
        { id: row.id, title: row.title, url: row.url, category: CATEGORY, aliases: row.aliases,
          description: row.description, icon: row.icon, breadcrumbs: row.breadcrumbs, parentId: row.parent_id }
      end
    end

    KIND_ORDER = { "exact" => 0, "prefix" => 1, "content" => 2, "fuzzy" => 3 }.freeze

    def self.normalize(text) = text.to_s.unicode_normalize(:nfkc).downcase.gsub(/[^[:alnum:]]+/, " ").strip

    def self.match_kind(row, needle)
      names = [ row.title, *row.aliases ].map { |name| normalize(name) }
      return "exact" if names.include?(needle)
      return "prefix" if names.any? { |name| name.start_with?(needle) }
      return "content" if names.any? { |name| name.include?(needle) }

      words = needle.split
      "fuzzy" if row.haystack.present? && words.all? { |word| row.haystack.include?(word) }
    end

    # Presentation only: a request never supplies a title, URL or ordering.
    def self.rows(user)
      core = CorePages.visible_to(user).map { |definition| core_row(definition) }
      taken = core.map(&:url)
      pages = PluginPages.all
      plugin = plugin_rows(user, pages).reject { |row| taken.include?(row.url) }.uniq(&:url)
      profile = profile_row(user, pages)
      (core + [ profile ].compact + plugin).each_with_index.sort_by { |row, index| [ row.order, index ] }.map(&:first)
    end

    def self.core_row(definition)
      group = group_label(definition.group)
      parent = definition.parent && CorePages.by_key[definition.parent]
      roots = %i[admin settings].include?(definition.area) ? [ group_label(definition.area.to_s) ] : []
      crumbs = (roots + [ group ]).uniq + [ parent&.title ].compact
      build(definition.id, definition.title, definition.path, definition.aliases, definition.description,
        definition.icon, crumbs, parent&.id, definition.order)
    end

    # The detail route belongs to whichever plugin declares "/profiles/:id".
    # Without that registration (plugin disabled, directory hidden) there is
    # nothing to open.
    def self.profile_available?(user, pages)
      path = "/profiles/#{user.id}"
      pages.any? { |page| page.paths.include?("/profiles/:id") && PluginPages.authorized?(page, user, path) }
    end

    def self.profile_row(user, pages)
      return unless profile_available?(user, pages)

      build(Syrus::Host::Navigation.page("core.#{CorePages::PROFILE_KEY}"),
        I18n.t("navigation.pages.profile.title"), "/profiles/#{user.id}",
        Array(I18n.t("navigation.pages.profile.aliases", default: [])), I18n.t("navigation.pages.profile.description"),
        "team", [ group_label("account") ], nil, 75)
    end

    def self.plugin_rows(user, all_pages)
      pages = all_pages.select { |page| PluginPages.authorized?(page, user) }
      titles = pages.index_by(&:key)
      pages.map do |page|
        parent = page.parent && titles[page.parent]
        area = page.admin ? "admin" : (page.section == "settings" ? "settings" : "plugin")
        crumbs = [ group_label(area), admin_group_label(page), parent && title_for(parent) ].compact
        meta = Page.metadata(page.navigation).fetch(:navigation, {})
        aliases = meta.fetch(:aliasKeys, []).filter_map { |key| FrontendText.t(key, plugin: page.plugin) }
        description = meta[:descriptionKey] && FrontendText.t(meta[:descriptionKey], plugin: page.plugin)
        build(PluginPages.id(page), title_for(page), page.path, aliases, description, meta[:icon] || page.icon, crumbs,
          parent && PluginPages.id(parent), 1000 + page.order)
      end
    end

    # Admin pages sit under the group their registration names, as in the admin
    # menu. An unknown or missing group is the menu's ungrouped fallback.
    ADMIN_GROUPS = %w[operations observability users_access system product_data].freeze

    def self.admin_group_label(page)
      return unless page.admin && ADMIN_GROUPS.include?(page.group_id)

      group_label("admin_#{page.group_id}")
    end

    # The registration's localized label key wins; its plain label is the legacy default.
    def self.title_for(page)
      (page.label_key && FrontendText.t(page.label_key, plugin: page.plugin)) || page.label
    end

    def self.build(id, title, url, aliases, description, icon, breadcrumbs, parent_id, order)
      haystack = normalize([ title, *aliases, description, *breadcrumbs ].compact.join(" "))
      Row.new(id:, title:, url:, aliases:, description: description.presence, icon:, breadcrumbs:,
        parent_id:, order:, haystack:)
    end

    def self.group_label(group) = I18n.t("navigation.groups.#{group}")
  end
end
