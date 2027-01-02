module CredentialStore
  extend Syrus::Host::PluginApi

  INVARIANT_PACK_ROOT = File.expand_path("../config/invariant_packs", __dir__).freeze

  syrus_plugin "credential_store" do
    provides "data_invariants:rule_pack" => "CredentialStore"
    requires_syrus nil
    experimental true
    display_name "Credential Store"
    description "Encrypted, scoped credential records and credential access audit history."
    long_description "Credential Store is the bundled home for generic credential records that do not belong as one-off encrypted columns on User. It stores payloads as encrypted blobs, keeps only safe metadata in displayable JSON columns, and records credential access attempts without retaining payload material."
    homepage "https://github.com/tkadauke/syrus"
    icon_url "/plugin-icons/credential_store.svg"
    author "Thomas Kadauke"
    category "agent_capability"
    default_enabled false
    disableable true

    credential_types [
      { name: "credential_store.postgresql_connection", label: "PostgreSQL connection", description: "Password for a saved PostgreSQL profile." },
      {
        name: "ssh_private_key",
        label: "SSH private key",
        description: "Private key material for SSH access with destination authorization and explicitly confirmed host-key identity.",
        typed_consumer: {
          name: "credential_store_ssh_exec",
          description: "Execute a permission-authorized SSH command without exposing the private key."
        }
      },
      { name: "token", label: "Token", description: "Opaque token material constrained by safe metadata and target policy." },
      { name: "json", label: "JSON credential", description: "Opaque JSON credential material constrained by safe metadata and target policy." },
      { name: "env", label: "Environment credential", description: "Environment-style secret material constrained by safe metadata and target policy." },
      { name: "file_blob", label: "File blob", description: "Opaque file payload material constrained by safe metadata and target policy." },
      { name: "credential_store.generic", label: "Generic secret", description: "Opaque credential material with safe display metadata." },
      { name: "credential_store.ssh_key", label: "SSH key", description: "SSH key material constrained by host, user, or fingerprint metadata." },
      { name: "credential_store.kubeconfig", label: "Kubeconfig", description: "Kubernetes configuration constrained by context or cluster metadata." },
      { name: "credential_store.url_token", label: "URL token", description: "Token material constrained to one or more URL prefixes." }
    ]
    cli_commands [
      { path: %w[credential types], summary: "List credential type names", handler: "CredentialStore::Cli::Types", flags: [ { name: "json", type: :boolean, default: false } ] },
      { path: %w[credential credentials], summary: "List accessible credential handles", handler: "CredentialStore::Cli::Credentials", flags: [ { name: "json", type: :boolean, default: false }, { name: "type" } ] },
      { path: %w[credential_store types], summary: "List credential type names", handler: "CredentialStore::Cli::Types", flags: [ { name: "json", type: :boolean, default: false } ] },
      { path: %w[credential_store credentials], summary: "List accessible credential handles", handler: "CredentialStore::Cli::Credentials", flags: [ { name: "json", type: :boolean, default: false }, { name: "type" } ] }
    ]
    step_environment credential_leases: "CredentialStore::StepCredentials"
    data_policy purge_contributors: "CredentialStore::PurgeContributor"
    provides ecosystem: "CredentialStore::DeployCredentialEcosystem", key: :credential_store, provisional: %i[deploy_credential list_credentials database_connections]
    provides action_provider: "CredentialStore::ActionProvider"
    provides admin_pages: "CredentialStore::AdminPages",
             sidebar_pages: "CredentialStore::SidebarPages"
    toolkit workflow_tools: "CredentialStore::WorkflowToolSet", chat_tools: "CredentialStore::ChatToolSet", permissions: "CredentialStore::PermissionProvider"
    route :get, "/api/v1/app/credential_store/credentials", to: "api/v1/app/credential_store/credentials#index"
    route :post, "/api/v1/app/credential_store/credentials", to: "api/v1/app/credential_store/credentials#create"
    route :get, "/api/v1/app/credential_store/credentials/:id", to: "api/v1/app/credential_store/credentials#show"
    route :patch, "/api/v1/app/credential_store/credentials/:id", to: "api/v1/app/credential_store/credentials#update"
    route :post, "/api/v1/app/credential_store/credentials/:id/rotate", to: "api/v1/app/credential_store/credentials#rotate"
    route :post, "/api/v1/app/credential_store/credentials/:id/revoke", to: "api/v1/app/credential_store/credentials#revoke"
    route :post, "/api/v1/app/credential_store/ssh_host_keys/probe", to: "api/v1/app/credential_store/credentials#probe_host_key"
    route :post, "/api/v1/app/credential_store/ssh_host_keys/inspect", to: "api/v1/app/credential_store/credentials#inspect_host_key"
    route :post, "/api/v1/app/credential_store/ssh_host_keys/confirm", to: "api/v1/app/credential_store/credentials#confirm_host_key"
    route :delete, "/api/v1/app/credential_store/credentials/:id", to: "api/v1/app/credential_store/credentials#revoke"
    route :post, "/api/v1/app/credential_store/leases", to: "api/v1/app/credential_store/leases#create"
    route :post, "/api/v1/app/credential_store/exec_material", to: "api/v1/app/credential_store/leases#exec_material"
    route :post, "/api/v1/app/credential_store/exec/audit", to: "api/v1/app/credential_store/leases#exec_audit"
    route :post, "/api/v1/app/credential_store/ssh_agent", to: "api/v1/app/credential_store/leases#ssh_agent"
    route :post, "/api/v1/app/credential_store/ssh_agent/audit", to: "api/v1/app/credential_store/leases#ssh_agent_audit"
    route :get, "/credential_store", to: "spa#show"
    route :get, "/admin/credential_store", to: "spa#show"
    frontend routes: {
          "credential_store/CredentialStoreAdmin" => "app/frontend/routes/CredentialStoreAdmin.tsx"
        },
        i18n: [ "app/frontend/i18n/locales/*/credential_store.json" ]
  end
end
