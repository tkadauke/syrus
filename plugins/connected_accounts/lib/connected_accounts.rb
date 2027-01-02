module ConnectedAccounts
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "connected_accounts" do
    provides "data_invariants:rule_pack" => "ConnectedAccounts"
    requires_syrus nil
    experimental true
    display_name "Connected accounts"
    display_name_i18n_key "connected_accounts:plugin.display_name"
    category     "tooling"
    author       "Thomas Kadauke"
    icon_url     "/plugin-icons/connected_accounts.svg"
    description  "Broker access to user-owned external accounts without exposing long-lived credentials."
    description_i18n_key "connected_accounts:plugin.description"
    long_description "Connected Accounts owns external account metadata and brokers short-lived, authorized access to OAuth credentials stored by Credential Store."
    long_description_i18n_key "connected_accounts:plugin.long_description"
    default_enabled false
    disableable true
    depends_on [ "credential_store" ]
    hosts :provider
    provides "connected_accounts:provider" => [
      {
        provider: "ConnectedAccounts::FakeProvider",
        key: "fake",
        display_name: "Fake service",
        capabilities: %w[authorization exchange_code refresh revoke identity validate events],
        callback_route: "/api/v1/app/connected_accounts/callback/fake",
        supports_read_only: true,
        scopes: [
          {
            key: "fake.read",
            label: "Read fake records",
            risk: "low",
            read_only: true,
            syrus_capabilities: [ "records.read@v1" ]
          },
          {
            key: "fake.write",
            label: "Change fake records",
            risk: "high",
            read_only: false,
            syrus_capabilities: [ "records.write@v1" ]
          }
        ]
      },
      {
        provider: "ConnectedAccounts::GenericOauth2Provider", key: "generic_oauth2", display_name: "Generic OAuth 2",
        capabilities: %w[authorization exchange_code refresh revoke identity validate],
        callback_route: "/api/v1/app/connected_accounts/callback/generic_oauth2", supports_read_only: true,
        scopes: [
          { key: "read", label: "Read account data", risk: "low", read_only: true, syrus_capabilities: [ "account.read@v1" ] },
          { key: "write", label: "Change account data", risk: "high", read_only: false, syrus_capabilities: [ "account.write@v1" ] }
        ]
      }
    ]
    credential_types [
      {
        name: "connected_accounts.oauth",
        label: "Connected account credentials",
        description: "OAuth or personal API token payload for a connected external account.",
        typed_consumer: {
          name: "connected_accounts.broker",
          description: "Brokered in-memory access to connected account tokens."
        }
      }
    ]
    while_enabled("provider contract") do
      ConnectedAccounts::ProviderRegistry.load!
      nil
    end
    data_policy retention_policies: "ConnectedAccounts::RetentionPolicy"
    provides action_provider: [ "ConnectedAccounts::AccountActions", "ConnectedAccounts::SettingsActions" ]
    provides admin_pages: "ConnectedAccounts::AdminPages",
             sidebar_pages: "ConnectedAccounts::SidebarPages"
    toolkit permissions: "ConnectedAccounts::PermissionProvider"
    route :get, "/api/v1/app/connected_accounts/accounts", to: "api/v1/app/connected_accounts/accounts#index"
    route :patch, "/api/v1/app/connected_accounts/accounts/:id", to: "api/v1/app/connected_accounts/accounts#update"
    route :patch, "/api/v1/app/connected_accounts/memory_store", to: "api/v1/app/connected_accounts/accounts#select_memory_store"
    route :post, "/api/v1/app/connected_accounts/personal_tokens", to: "api/v1/app/connected_accounts/accounts#create_personal_token"
    route :patch, "/api/v1/app/connected_accounts/accounts/:id/personal_token", to: "api/v1/app/connected_accounts/accounts#rotate_personal_token"
    route :get, "/api/v1/app/connected_accounts/connect/:provider", to: "api/v1/app/connected_accounts/oauth#start"
    route :get, "/api/v1/app/connected_accounts/callback/:provider", to: "api/v1/app/connected_accounts/oauth#callback"
    route :delete, "/api/v1/app/connected_accounts/accounts/:id", to: "api/v1/app/connected_accounts/accounts#destroy"
    route :get, "/api/v1/app/admin/connected_accounts/instance_accounts", to: "api/v1/app/connected_accounts/instance_accounts#index"
    route :post, "/api/v1/app/admin/connected_accounts/instance_accounts", to: "api/v1/app/connected_accounts/instance_accounts#create"
    route :delete, "/api/v1/app/admin/connected_accounts/instance_accounts/:id", to: "api/v1/app/connected_accounts/instance_accounts#destroy"
    route :get, "/api/v1/app/admin/connected_accounts/provider_config", to: "api/v1/app/connected_accounts/provider_configs#show"
    route :patch, "/api/v1/app/admin/connected_accounts/provider_config", to: "api/v1/app/connected_accounts/provider_configs#update"
    route :get, "/api/v1/app/admin/connected_accounts/provider_configs", to: "api/v1/app/connected_accounts/provider_configs#index"
    route :get, "/api/v1/app/admin/connected_accounts/provider_configs/:provider", to: "api/v1/app/connected_accounts/provider_configs#show"
    route :patch, "/api/v1/app/admin/connected_accounts/provider_configs/:provider", to: "api/v1/app/connected_accounts/provider_configs#update"
    route :get, "/admin/connected_accounts", to: "spa#show"
    route :get, "/settings/connected_accounts", to: "spa#show"
    frontend routes: {
      "connected_accounts/ConnectedAccountsAdmin" => "app/frontend/routes/ConnectedAccountsAdmin.tsx",
      "connected_accounts/ConnectedAccountsSettings" => "app/frontend/routes/ConnectedAccountsSettings.tsx"
    },
      i18n: [ "app/frontend/i18n/locales/*/connected_accounts.json" ]
  end
end
