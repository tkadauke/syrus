module Navigation
  # Every human-facing core page, defined once outside any dialog. The sidebar,
  # settings, admin and account menus in the SPA link to these same paths;
  # spec/services/navigation/core_pages_spec.rb compares them with the
  # frontend so a menu entry cannot appear without a definition here.
  #
  # Redirects, API endpoints, templates for single records and actions that
  # create or change data are deliberately absent.
  module CorePages
    Definition = Data.define(:key, :path, :area, :group, :order, :icon, :parent, :access, :flag) do
      def id = Syrus::Host::Navigation.page("core.#{key}")
      def i18n_key = key.tr(".", "_")
      def admin? = access == :admin

      # Plain text in the user's locale. Strings come only from backend locale
      # files, never from a request.
      def title = I18n.t("navigation.pages.#{i18n_key}.title")
      def description = I18n.t("navigation.pages.#{i18n_key}.description")
      def aliases = Array(I18n.t("navigation.pages.#{i18n_key}.aliases", default: [])).map(&:to_s)
    end

    def self.page(key, path, area:, group:, order:, icon: nil, parent: nil, access: :user, flag: nil)
      Definition.new(key:, path:, area:, group:, order:, icon:, parent:, access:, flag:)
    end

    FLAGS = {
      # The admin Features page only exists once the instance declares features.
      features_declared: -> { Features::SyncFromYaml.declarations.any? }
    }.freeze

    QUEUE_TABS = %w[active pending failed recurring workers].freeze

    DEFINITIONS = [
      page("dashboard", "/dashboard", area: :main, group: "dashboard", order: 10, icon: "dashboard"),
      page("dashboard.jobs", "/dashboard/jobs", area: :main, group: "dashboard", order: 11, icon: "dashboard", parent: "dashboard"),
      page("dashboard.epics", "/dashboard/epics", area: :main, group: "dashboard", order: 12, icon: "dashboard", parent: "dashboard"),
      page("dashboard.workflows", "/dashboard/workflows", area: :main, group: "dashboard", order: 13, icon: "dashboard", parent: "dashboard"),
      page("landing_queue", "/landing_lanes", area: :main, group: "dashboard", order: 14, icon: "timeline", parent: "dashboard"),
      page("repositories", "/repositories", area: :main, group: "workspace", order: 20, icon: "repository"),
      page("chat_search", "/chats/search", area: :main, group: "workspace", order: 30),
      page("notifications", "/notifications", area: :main, group: "workspace", order: 40),
      page("permission_inbox", "/permissions/inbox", area: :main, group: "workspace", order: 50, icon: "lock"),
      page("connection", "/connection", area: :main, group: "workspace", order: 60),
      page("instance", "/instance", area: :main, group: "account", order: 70),

      page("settings_profile", "/profile", area: :settings, group: "account", order: 100, icon: "team"),
      page("settings_credentials", "/credentials", area: :settings, group: "account", order: 110, icon: "lock"),
      page("settings_agent", "/settings/agent", area: :settings, group: "account", order: 120),
      page("settings_preferences", "/settings/preferences", area: :settings, group: "account", order: 130),
      page("settings_permissions", "/settings/permissions", area: :settings, group: "account", order: 140, icon: "lock"),
      page("settings_notifications", "/notifications/settings", area: :settings, group: "product", order: 150),
      page("settings_themes", "/settings/themes", area: :settings, group: "product", order: 160),
      page("settings_documents", "/documents", area: :settings, group: "workspace", order: 170, icon: "document"),
      page("settings_tags", "/tags", area: :settings, group: "workspace", order: 180),
      page("settings_connected_platforms", "/settings/connected_platforms", area: :settings, group: "integrations", order: 190),
      page("design_system", "/design_system", area: :settings, group: "product", order: 200),

      page("admin", "/admin", area: :admin, group: "admin", order: 300, icon: "server", access: :admin),
      page("admin_queue", "/admin/queue", area: :admin, group: "admin_operations", order: 310, icon: "server", access: :admin),
      *QUEUE_TABS.each_with_index.map do |tab, index|
        page("admin_queue_#{tab}", "/admin/queue/#{tab}", area: :admin, group: "admin_operations", order: 311 + index, icon: "server", parent: "admin_queue", access: :admin)
      end,
      page("admin_stuck", "/admin/stuck", area: :admin, group: "admin_operations", order: 320, access: :admin),
      page("admin_work_units", "/admin/work_units", area: :admin, group: "admin_operations", order: 330, access: :admin),
      page("admin_maintenance_tasks", "/admin/maintenance_tasks", area: :admin, group: "admin_operations", order: 340, access: :admin),
      page("admin_processes", "/admin/processes", area: :admin, group: "admin_operations", order: 350, access: :admin),
      page("admin_runtime_images", "/admin/runtime_images", area: :admin, group: "admin_operations", order: 355, access: :admin),
      page("admin_activity", "/admin/activity", area: :admin, group: "admin_operations", order: 360, icon: "activity", access: :admin),
      page("admin_reconciler_activity", "/admin/reconciler_activity", area: :admin, group: "admin_operations", order: 370, access: :admin),
      page("admin_console", "/admin/console", area: :admin, group: "admin_observability", order: 380, icon: "terminal", access: :admin),
      page("admin_resource_admission", "/admin/resource_admission", area: :admin, group: "admin_observability", order: 390, access: :admin),
      page("admin_browser_errors", "/admin/browser_errors", area: :admin, group: "admin_observability", order: 400, access: :admin),
      page("admin_backend_exceptions", "/admin/backend_exceptions", area: :admin, group: "admin_observability", order: 410, access: :admin),
      page("admin_mcp_tool_usage", "/admin/mcp_tool_usage", area: :admin, group: "admin_observability", order: 420, access: :admin),
      page("admin_users", "/admin/users", area: :admin, group: "admin_users_access", order: 430, icon: "team", access: :admin),
      page("admin_teams", "/admin/teams", area: :admin, group: "admin_users_access", order: 440, icon: "team", access: :admin),
      page("admin_invitations", "/invitations", area: :admin, group: "admin_users_access", order: 450, access: :admin),
      page("admin_github_app", "/admin/github_app/register", area: :admin, group: "admin_users_access", order: 460, access: :admin),
      page("admin_installations", "/admin/installations", area: :admin, group: "admin_users_access", order: 470, access: :admin),
      page("admin_settings", "/settings/edit", area: :admin, group: "admin_system", order: 480, access: :admin),
      page("admin_environment_policy", "/admin/environment_policy", area: :admin, group: "admin_system", order: 490, access: :admin),
      page("admin_environment_network_rules", "/admin/environment_policy/network_rules", area: :admin, group: "admin_system", order: 491, parent: "admin_environment_policy", access: :admin),
      page("admin_retention_settings", "/admin/retention_settings", area: :admin, group: "admin_system", order: 500, access: :admin),
      page("admin_features", "/admin/features", area: :admin, group: "admin_system", order: 510, access: :admin, flag: :features_declared),
      page("admin_plugins", "/admin/plugins", area: :admin, group: "admin_system", order: 520, icon: "server", access: :admin),
      page("admin_plugin_services", "/admin/plugin_services", area: :admin, group: "admin_system", order: 530, access: :admin),
      page("admin_scoped_chat_events", "/admin/scoped_chat_events", area: :admin, group: "admin_product_data", order: 540, access: :admin)
    ].freeze

    # The signed-in user's own public profile has no fixed path.
    PROFILE_KEY = "profile".freeze

    def self.by_key = @by_key ||= DEFINITIONS.index_by(&:key).freeze
    def self.namespaces = DEFINITIONS.map { |definition| "page:core.#{definition.key}" } + [ "page:core.#{PROFILE_KEY}" ]

    # Definitions the user may open right now. Authorization is decided here on
    # the server; a forbidden destination is never returned or resolvable.
    def self.visible_to(user)
      DEFINITIONS.select do |definition|
        (!definition.admin? || user.admin?) && (definition.flag.nil? || FLAGS.fetch(definition.flag).call)
      end
    end
  end
end
