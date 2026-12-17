require "rails_helper"
require Rails.root.join("db/migrate/20261217151912_rename_cognition_memory_to_cognitum_memory")

RSpec.describe RenameCognitionMemoryToCognitumMemory, :ci_only do
  let(:migration) { described_class.new }

  after { migration.up }

  it "preserves plugin enablement, the selected store, and connected accounts across the rename" do
    user = Factories.user
    user.update_column(:memory_store_provider, "cognition")
    account = create_legacy_account(user)
    plugin = PluginRecord.find_or_initialize_by(name: "cognition_memory")
    plugin.update!(enabled: false, ever_enabled: true, config: { "kept" => true })

    migration.up

    expect(user.reload.memory_store_provider).to eq("cognitum")
    expect(account.reload.provider).to eq("cognitum")
    migrated_plugin = PluginRecord.find_by!(name: "cognitum_memory")
    expect(migrated_plugin).to have_attributes(enabled: false, ever_enabled: true)
    expect(migrated_plugin.config).to eq("kept" => true)
  end

  it "is reversible for rolling back the release" do
    user = Factories.user(memory_store_provider: "cognitum")
    account = create_legacy_account(user).tap { |record| record.update_column(:provider, "cognitum") }

    migration.down

    expect(user.reload.memory_store_provider).to eq("cognition")
    expect(account.reload.provider).to eq("cognition")
  end

  def create_legacy_account(user)
    credential = CredentialStore::Credential.create!(name: "legacy-cognition-#{user.id}",
      credential_type: "connected_accounts.oauth", scope_type: "user", scope_id: user.id,
      owner_user: user, created_by: user, payload: JSON.generate(access_token: "stored-secret"),
      safe_metadata: { "refreshable" => false },
      target_constraints: { "allowed_url_prefixes" => [ CognitumMemory::Client::ENDPOINT.to_s ] },
      allowed_surfaces: [ "api" ], allowed_tools: [ "connected_accounts.broker" ])
    ConnectedAccounts::Account.create!(provider: "cognition", display_label: "Cognitum account",
      granted_scopes: %w[cognition.read cognition.write], scope_ceiling: %w[cognition.read cognition.write],
      status: "connected", owner_kind: "user", owner_user: user, credential_store_credential: credential,
      read_only: false, acting_modes: [ "as_owner" ])
  end
end
