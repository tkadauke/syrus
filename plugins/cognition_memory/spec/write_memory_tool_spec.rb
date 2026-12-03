require "rails_helper"

RSpec.describe CognitionMemory::WriteMemoryTool do
  let(:user) { Factories.user }
  let(:context) { instance_double(McpToolContext, user:) }
  let(:access) { instance_double(ConnectedAccounts::Access) }
  let(:client) { instance_double(CognitionMemory::Client) }

  before do
    user.update!(memory_store_provider: "cognition")
    allow(Syrus::Host::ToolContext).to receive(:from_server_context).and_return(context)
    allow(ConnectedAccounts::AccountClient).to receive(:with_access).and_yield(access)
    allow(access).to receive(:with_token).and_yield("remote-secret")
    allow(CognitionMemory::Client).to receive(:new).with(token: "remote-secret").and_return(client)
  end

  it "turns 'memorize this: I have six dogs' into a confirmed Cognition write" do
    account = create_account(scopes: %w[cognition.read cognition.write], read_only: false)
    allow(client).to receive(:remember).with(text: "I have six dogs", project_key: nil)
      .and_return("status" => "saved", "message" => "stored")

    result = described_class.call(content: "I have six dogs", server_context: Object.new)

    expect(result).not_to be_error
    expect(result.content.sole).to include(text: "Saved to Cognition.", status: "saved")
    expect(ConnectedAccounts::AccountClient).to have_received(:with_access).with(hash_including(
      account:, scopes: [ "cognition.write" ], purpose: "Write user-approved Cognition memory"
    ))
  end

  it "reports an upstream draft without claiming persistence" do
    create_account(scopes: %w[cognition.read cognition.write], read_only: false)
    allow(client).to receive(:remember).and_return("status" => "drafted")

    result = described_class.call(content: "I have six dogs", server_context: Object.new)

    expect(result.content.sole.fetch(:text)).to include("draft", "not been approved or saved")
  end

  it "returns actionable guidance and makes no request for a read-only key" do
    create_account(scopes: %w[cognition.read], read_only: true)

    result = described_class.call(content: "I have six dogs", server_context: Object.new)

    expect(result).to be_error
    expect(result.content.sole.fetch(:text)).to include("Reconnect", "retrieval remains available")
    expect(ConnectedAccounts::AccountClient).not_to have_received(:with_access)
  end

  def create_account(scopes:, read_only:)
    credential = CredentialStore::Credential.create!(name: "cognition-write-#{user.id}",
      credential_type: "connected_accounts.oauth", scope_type: "user", scope_id: user.id,
      owner_user: user, created_by: user, payload: JSON.generate(access_token: "stored-secret"),
      safe_metadata: { "refreshable" => false },
      target_constraints: { "allowed_url_prefixes" => [ CognitionMemory::Client::ENDPOINT.to_s ] },
      allowed_surfaces: [ "api" ], allowed_tools: [ "connected_accounts.broker" ])
    ConnectedAccounts::Account.create!(provider: "cognition", display_label: "Cognition account",
      granted_scopes: scopes, scope_ceiling: scopes, status: "connected", owner_kind: "user", owner_user: user,
      credential_store_credential: credential, read_only:, acting_modes: [ "as_owner" ])
  end
end
