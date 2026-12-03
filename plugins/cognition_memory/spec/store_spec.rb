require "rails_helper"

RSpec.describe CognitionMemory::Store do
  let(:owner) { Factories.user }
  let(:other_user) { Factories.user }
  let(:access) { instance_double(ConnectedAccounts::Access) }
  let(:client) { instance_double(CognitionMemory::Client) }

  before do
    allow(ConnectedAccounts::AccountClient).to receive(:with_access).and_yield(access)
    allow(access).to receive(:with_token).and_yield("remote-secret")
    allow(CognitionMemory::Client).to receive(:new).with(token: "remote-secret").and_return(client)
  end

  it "injects approved matches into workflow prompts and chat context" do
    create_account(owner)
    allow(client).to receive(:assist).and_return("skills" => [ { "summary" => "Prefer the focused contract spec." } ])

    prompt = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))
    lines = described_class.chat_context_lines(Syrus::Plugin::MemoryStore::ChatContext.new(
      user: owner, repository_ids: [], byte_budget: 1_000
    ))

    expect(prompt).to eq("Prefer the focused contract spec.")
    expect(lines).to eq([ "  - Prefer the focused contract spec." ])
  end

  it "does not use another user's Cognition account" do
    create_account(owner)

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: other_user, repository_ids: []))

    expect(result).to eq("")
    expect(ConnectedAccounts::AccountClient).not_to have_received(:with_access)
  end

  it "does not inject unconfirmed material" do
    create_account(owner)
    allow(client).to receive(:assist).and_return(
      "requires_confirmation" => true,
      "skills" => [ { "summary" => "Unapproved draft" } ]
    )

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))

    expect(result).to eq("")
  end

  it "falls back safely when Cognition is unavailable" do
    create_account(owner)
    allow(client).to receive(:assist).and_raise(CognitionMemory::Client::Unavailable, "remote content")

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))

    expect(result).to eq("")
  end

  it "bounds remote collections while rendering prompt context" do
    create_account(owner)
    allow(client).to receive(:assist).and_return(
      "skills" => Array.new(described_class::MAX_CONTEXT_ITEMS + 1) { { "summary" => "é" * 1_000 } }
    )

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))

    expect(result.bytesize).to eq(described_class::MAX_CONTEXT_BYTES)
    expect(result).to be_valid_encoding
  end

  it "describes Cognition's approval boundary in chat instructions" do
    text = described_class.chat_instructions(Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: nil))

    expect(text).to include(
      "human-approved", "cognition_write_memory", "Never claim",
      "reconnect Cognition with a write-capable key", "Retrieval continues working"
    )
  end

  def create_account(user)
    credential = CredentialStore::Credential.create!(name: "cognition-spec-#{user.id}",
      credential_type: "connected_accounts.oauth", scope_type: "user", scope_id: user.id,
      owner_user: user, created_by: user, payload: JSON.generate(access_token: "stored-secret"),
      safe_metadata: { "refreshable" => false },
      target_constraints: { "allowed_url_prefixes" => [ CognitionMemory::Client::ENDPOINT.to_s ] },
      allowed_surfaces: [ "api" ], allowed_tools: [ "connected_accounts.broker" ])
    ConnectedAccounts::Account.create!(provider: "cognition", display_label: "Cognition account",
      granted_scopes: [ "cognition.read" ], scope_ceiling: [ "cognition.read" ], status: "connected",
      owner_kind: "user", owner_user: user, credential_store_credential: credential,
      read_only: true, acting_modes: [ "as_owner" ])
  end
end
