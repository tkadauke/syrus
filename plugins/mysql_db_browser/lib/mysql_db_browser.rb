module MysqlDbBrowser
  extend Syrus::Host::PluginApi

  def self.user_from_server_context(server_context)
    if server_context[:chat_session]
      server_context[:chat_session].user
    else
      Syrus::Host::McpTools.run_from_context(server_context).job.user
    end
  end

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "mysql_db_browser" do
    provides "data_invariants:rule_pack" => "MysqlDbBrowser"
    requires_syrus nil
    experimental true
    display_name "DB Browser"
    description "Manage and browse MySQL and PostgreSQL connections through Credential Store."
    long_description "DB Browser lets admins register MySQL and PostgreSQL connections, inspect MySQL and PostgreSQL schemas, browse table contents, and run controlled queries from the Syrus admin UI. Secret material is stored through Credential Store and connections are explicit per database target.\n\nThis plugin is separate from Admin MySQL: Admin MySQL inspects Syrus' own runtime database, while DB Browser is for operator-managed external databases that Syrus may need to inspect."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/mysql_db_browser.svg"
    author "Thomas Kadauke"
    category "tooling"
    default_enabled false
    disableable true
    depends_on [ "credential_store" ]
    credential_types [
      { name: "mysql_db_browser.connection", label: "MySQL DB Browser connection", description: "Password or DSN secret material for an external MySQL DB Browser connection." }
    ]
    provides action_provider: "MysqlDbBrowser::ActionProvider"
    provides sidebar_pages: "MysqlDbBrowser::SidebarPages"
    toolkit workflow_tools: "MysqlDbBrowser::WorkflowToolSet", chat_tools: "MysqlDbBrowser::ChatToolSet", permissions: "MysqlDbBrowser::PermissionProvider"
    route :get, "/api/v1/app/admin/mysql_connections", to: "api/v1/app/admin/mysql_connections#index"
    route :get, "/api/v1/app/admin/mysql_connections/credential_scope_options", to: "api/v1/app/admin/mysql_connections#credential_scope_options"
    route :post, "/api/v1/app/admin/mysql_connections", to: "api/v1/app/admin/mysql_connections#create"
    route :patch, "/api/v1/app/admin/mysql_connections/:id", to: "api/v1/app/admin/mysql_connections#update"
    route :delete, "/api/v1/app/admin/mysql_connections/:id", to: "api/v1/app/admin/mysql_connections#destroy"
    route :post, "/api/v1/app/admin/mysql_connections/test", to: "api/v1/app/admin/mysql_connections#test_connection"
    route :post, "/api/v1/app/admin/mysql_connections/:id/test", to: "api/v1/app/admin/mysql_connections#test_connection"
    route :get, "/api/v1/app/admin/mysql_connections/:id/schema", to: "api/v1/app/admin/mysql_schema#databases"
    route :get, "/api/v1/app/admin/mysql_connections/:id/schema/:database/tables", to: "api/v1/app/admin/mysql_schema#tables"
    route :get, "/api/v1/app/admin/mysql_connections/:id/schema/:database/tables/:table", to: "api/v1/app/admin/mysql_schema#show"
    route :get, "/api/v1/app/admin/mysql_connections/:id/schema/:database/tables/:table/content", to: "api/v1/app/admin/mysql_query#content"
    route :post, "/api/v1/app/admin/mysql_connections/:id/query", to: "api/v1/app/admin/mysql_query#execute"
    route :get, "/api/v1/app/admin/mysql_connections/:id/schema/:database/query_builder", to: "api/v1/app/admin/mysql_query#query_builder"
    frontend routes: {
          "mysql_db_browser/MysqlConnections" => "app/frontend/routes/MysqlConnections.tsx"
        },
        i18n: [ "app/frontend/i18n/locales/*/mysql_db_browser.json" ]
  end
end
