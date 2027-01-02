module Navigation
  # Destinations enabled plugins already declare as sidebar, settings and admin
  # pages. They are read from the same surface contributions the SPA menus use,
  # so a plugin registers a page once and disabling the plugin withdraws it.
  module PluginPages
    NAMESPACE = "page:core.plugin".freeze
    Page = Data.define(:key, :plugin, :section, :label, :label_key, :path, :paths, :order, :icon, :admin,
      :navigation, :authorize_path, :parent, :group_id)

    # Sidebar pages first, then admin pages. Failed providers contribute nothing.
    # A sidebar and an admin page may share a plugin's id, so admin identities
    # carry their surface. Registrations that point at one path are one
    # destination, whichever surface declared it first.
    def self.all
      sidebar = collect(:sidebar_pages, :sidebar_page, admin: false)
      admin = collect(:admin_pages, :admin_page, admin: true)
      (sidebar + admin).flat_map { |page| [ page, *children(page) ] }
        .select { |page| Syrus::Host::Navigation::PART.match?(page.key) }
        .uniq(&:key).uniq(&:path)
    end

    # A page whose path is a template ("/profiles/:id") is not a destination.
    def self.routes = all.map(&:path).select { |path| Target.safe_path?(path) }

    def self.route?(path) = routes.include?(path)

    def self.collect(capability, extension_point, admin:)
      Syrus::Plugin::Surface.contributions(capability).flat_map do |provider|
        response = Syrus::PluginInvocation.call(extension_point:, provider:, operation: capability, on_decline: []) do
          Array(provider.public_send(capability)).filter_map { |page| build(provider, page, admin:) }
        end
        Array(Syrus::PluginInvocation.value(response))
      end
    end

    def self.build(provider, page, admin:)
      page = page.to_h.symbolize_keys
      return if admin && page[:search_only]

      id = page[:id].to_s
      path = page[:path].to_s
      return unless id.present? && Target.safe_path?(path)

      plugin = Syrus::PluginRegistry.plugin_name_for(provider) || page[:component].to_s.split("/").first.presence || "plugin"
      key = qualified(plugin, id)
      key = "#{key}.admin" if admin
      Page.new(key:, plugin:, section: page[:section].presence&.to_s || "primary",
        label: page[:label].to_s, label_key: page[:label_key].presence&.to_s, path:,
        paths: Array(page[:paths].presence || path).map(&:to_s), order: page[:order].to_i,
        icon: page[:icon].presence&.to_s, admin:, navigation: page[:navigation].is_a?(Hash) ? page[:navigation] : {},
        authorize_path: page[:authorize_path], parent: nil,
        group_id: page[:group_id].presence&.to_s)
    end

    # Children come from the validated navigation metadata, which already
    # requires an id, a safe path and a label key. A child whose label cannot be
    # resolved is withheld rather than given an invented title.
    def self.children(page)
      Array(Navigation::Page.metadata(page.navigation).dig(:navigation, :children)).filter_map do |child|
        label = Navigation::FrontendText.t(child[:labelKey], plugin: page.plugin) or next

        Page.new(key: "#{page.key}.#{child[:id]}", plugin: page.plugin, section: page.section,
          label:, label_key: child[:labelKey], path: child[:path], paths: [ child[:path] ],
          order: child[:order].to_i, icon: child[:icon].presence&.to_s, admin: page.admin,
          navigation: child, authorize_path: page.authorize_path, parent: page.key,
          group_id: page.group_id)
      end
    end

    # Plugin ids are often already prefixed with the plugin's own name.
    def self.qualified(plugin, id)
      key = id.start_with?("#{plugin}.") ? id : "#{plugin}.#{id}"
      key.gsub(/[^A-Za-z0-9_.-]/, "_")
    end

    def self.id(page) = Syrus::Host::Navigation.page("core.plugin", scope: page.key)

    # The page's own authorization hook, when it has one, asked about the
    # concrete URL being offered (a template page such as "/profiles/:id" is
    # judged by the real path, not its index). A hook that raises withholds the
    # destination.
    def self.authorized?(page, user, path = page.path)
      return false if page.admin && !user.admin?
      return true unless page.authorize_path.respond_to?(:call)

      page.authorize_path.call(path) ? true : false
    rescue StandardError
      false
    end
  end
end
