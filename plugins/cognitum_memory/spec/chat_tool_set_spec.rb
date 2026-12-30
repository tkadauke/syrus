require "rails_helper"
require_relative "support/cognitum_requests"

RSpec.describe CognitumMemory::ChatToolSet do
  include CognitumRequests

  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user:) }

  before do
    user.update!(memory_store_provider: "cognitum")
    allow(CognitumMemory).to receive(:enabled?).and_return(true)
  end

  it "advertises a confirmation-gated write only for a write-capable Cognitum account" do
    create_account(user, scopes: %w[cognition.read cognition.write], read_only: false)

    definitions = described_class.tool_definitions(tier: :essential, chat_session: chat)

    expect(described_class.available_for?(chat, tier: :essential)).to be(true)
    write = definitions.select { |tool| tool[:name] == "cognitum_write_memory" }.sole
    expect(write).to include(mutation: true)
    expect(write.fetch(:capability_descriptor)).to have_attributes(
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
    stub_cognitum("status" => "saved")

    result = described_class.new.handle("cognition_write_memory", { content: "remember this" }, server_context)

    expect(result.content.sole).to include(status: "saved")
    names = described_class.tool_definitions(tier: :essential, chat_session: chat).pluck(:name)
    expect(names).to include("cognitum_write_memory")
    expect(names).not_to include("cognition_write_memory")
  end
end
