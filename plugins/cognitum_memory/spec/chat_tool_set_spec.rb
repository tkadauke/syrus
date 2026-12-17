require "rails_helper"

RSpec.describe CognitumMemory::ChatToolSet do
  let(:user) { Factories.user }
  let(:chat) { instance_double(ChatSession, user:) }

  before do
    user.update!(memory_store_provider: "cognitum")
    allow(CognitumMemory).to receive(:enabled?).and_return(true)
  end

  it "advertises a confirmation-gated write only for a write-capable Cognitum account" do
    create_account(user, scopes: %w[cognition.read cognition.write], read_only: false)

    definitions = described_class.tool_definitions(tier: :essential, chat_session: chat)

    expect(described_class.available_for?(chat, tier: :essential)).to be(true)
    expect(definitions.sole).to include(name: "cognitum_write_memory", mutation: true)
    expect(definitions.sole.fetch(:capability_descriptor)).to have_attributes(
      effects: include(:external_write, :credential_use), maximum_autonomy: :invocation,
      defaults: satisfy { |values| values.values.all?(:ask) }
    )
  end

  it "does not advertise writes for a retrieval-only account while retrieval remains selected" do
    create_account(user, scopes: %w[cognition.read], read_only: true)

    expect(described_class.available_for?(chat, tier: :essential)).to be(false)
    expect(described_class.tool_definitions(tier: :essential, chat_session: chat)).to be_empty
    expect(CognitumMemory::Store.chat_instructions(Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: nil)))
      .to include("Cognitum supplies matched")
  end

  it "uses a write-capable account when another connected account is read-only" do
    read_account = create_account(user, scopes: %w[cognition.read], read_only: true)
    write_account = create_account(user, scopes: %w[cognition.read cognition.write], read_only: false)

    expect(described_class.write_account_for(user)).to eq(write_account)
    expect(described_class.write_account_for(user)).not_to eq(read_account)
    expect(described_class.available_for?(chat, tier: :essential)).to be(true)
  end

  it "does not advertise Cognitum writes when Agent Memory is selected" do
    create_account(user, scopes: %w[cognition.read cognition.write], read_only: false)
    user.update!(memory_store_provider: "agent_memory")

    expect(described_class.available_for?(chat, tier: :essential)).to be(false)
  end

  it "does not use another user's write-capable account" do
    create_account(Factories.user, scopes: %w[cognition.read cognition.write], read_only: false)

    expect(described_class.available_for?(chat, tier: :essential)).to be(false)
  end

  it "accepts the legacy agent-visible tool name without advertising it" do
    create_account(user, scopes: %w[cognition.read cognition.write], read_only: false)
    allow(CognitumMemory::WriteMemoryTool).to receive(:call).and_return(:response)

    result = described_class.new.handle("cognition_write_memory", { content: "remember this" }, Object.new)

    expect(result).to eq(:response)
    expect(described_class.tool_definitions(tier: :essential, chat_session: chat).map { |tool| tool.fetch(:name) })
      .to eq([ "cognitum_write_memory" ])
  end

  def create_account(owner, scopes:, read_only:)
    scope_suffix = scopes.join("-")
    credential = CredentialStore::Credential.create!(name: "cognition-tool-#{owner.id}-#{scope_suffix}",
      credential_type: "connected_accounts.oauth", scope_type: "user", scope_id: owner.id,
      owner_user: owner, created_by: owner, payload: JSON.generate(access_token: "stored-secret"),
      safe_metadata: { "refreshable" => false },
      target_constraints: { "allowed_url_prefixes" => [ CognitumMemory::Client::ENDPOINT.to_s ] },
      allowed_surfaces: [ "api" ], allowed_tools: [ "connected_accounts.broker" ])
    ConnectedAccounts::Account.create!(provider: "cognitum", display_label: "Cognitum account",
      granted_scopes: scopes, scope_ceiling: scopes, status: "connected", owner_kind: "user", owner_user: owner,
      credential_store_credential: credential, read_only:, acting_modes: [ "as_owner" ])
  end
end
