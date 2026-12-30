module App
  class SidebarPagesPayload
    def as_json(*)
      {
        pages: Syrus::Plugin::Surface.contributions(:sidebar_pages)
          .flat_map { |provider| pages_for(provider) }
          .each_with_index.sort_by { |page, index| [ page[:order].to_i, index ] }
          .map(&:first)
      }
    end

    def authorized?(route, path)
      pattern = route.path.sub(%r{\A/admin/}, "/")
      Syrus::Plugin::Surface.contributions(:sidebar_pages).any? do |provider|
        Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
          extension_point: :sidebar_page, provider:, operation: :sidebar_pages, on_decline: false
        ) do
          Array(provider.sidebar_pages).any? do |page|
            page[:component].to_s.start_with?("#{route.plugin_name}/") &&
              Array(page[:paths]).include?(pattern) && page[:authorize_path]&.call(path)
          end
        end)
      end
    end

    private

    def pages_for(provider)
      Syrus::PluginInvocation.value(Syrus::PluginInvocation.call(
        extension_point: :sidebar_page, provider:, operation: :sidebar_pages, on_decline: []
      ) do
        Array(provider.sidebar_pages).map { |page| page_payload(page) }
      end)
    end

    def page_payload(page)
      page = page.to_h.symbolize_keys
      {
        **Navigation::Page.metadata(page[:navigation]),
        id: page.fetch(:id).to_s,
        label: page.fetch(:label).to_s,
        label_key: page[:label_key].presence&.to_s,
        path: page.fetch(:path).to_s,
        paths: Array(page[:paths].presence || page[:path]).map(&:to_s),
        component: page[:component].presence&.to_s,
        # "primary" (the default) puts the page in the main sidebar nav;
        # "settings" puts it in the settings section's side nav, which is
        # where a per-user preferences-shaped page belongs; "hidden" is for a
        # page a plugin owns but that is reached some other way (search is
        # reached from the chrome's search bar, not a nav entry).
        section: page[:section].presence&.to_s || "primary",
        icon: page[:icon].presence&.to_s,
        # A path returning {"count": n}. The chrome polls it and renders the
        # number as a badge on the nav entry, so a plugin can show a live count
        # (terminal's open sessions) without core knowing what is being
        # counted. Omitted means no badge.
        badge_api_path: page[:badge_api_path].presence&.to_s,
        smart_folder_api_path: page[:smart_folder_api_path].presence&.to_s,
        smart_folder_subject: page[:smart_folder_subject].presence&.to_s,
        # Whether the sidebar should also render a generic, unfiltered "All
        # <label>" link above the subject's own smart folders. Defaults to
        # true for subjects (like Design Docs) with no built-in unfiltered
        # folder of their own; a subject that already registers one (like
        # Agent Activity's "All") sets this false to avoid a redundant
        # second "All" entry.
        smart_folder_all_link: page[:smart_folder_all_link].nil? ? true : ActiveModel::Type::Boolean.new.cast(page[:smart_folder_all_link]),
        **page.slice(:backlinks_api_path, :backlink_types),
        order: page[:order].to_i
      }
    end
  end
end
