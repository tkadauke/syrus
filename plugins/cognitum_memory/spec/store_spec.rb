require "rails_helper"
require_relative "support/cognitum_requests"

RSpec.describe CognitumMemory::Store do
  include CognitumRequests

  let(:owner) { Factories.user }
  let(:other_user) { Factories.user }

  it "injects approved matches into workflow prompts and chat context" do
    create_account(owner)
    stub_cognitum("skills" => [ { "summary" => "Prefer the focused contract spec." } ])

    prompt = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))
    lines = described_class.chat_context_lines(Syrus::Plugin::MemoryStore::ChatContext.new(
      user: owner, repository_ids: [], byte_budget: 1_000
    ))

    expect(prompt).to eq("Prefer the focused contract spec.")
    expect(lines).to eq([ "  - Prefer the focused contract spec." ])
  end

  it "does not use another user's Cognitum account" do
    create_account(owner)

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: other_user, repository_ids: []))

    expect(result).to eq("")
    expect(WebMock).not_to have_requested(:post, CognitumMemory::Client::ENDPOINT.to_s)
  end

  it "does not inject unconfirmed material" do
    create_account(owner)
    stub_cognitum(
      "requires_confirmation" => true,
      "skills" => [ { "summary" => "Unapproved draft" } ]
    )

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))

    expect(result).to eq("")
  end

  it "falls back safely when Cognitum is unavailable" do
    create_account(owner)
    # The credential broker wraps provider errors in ExecutionError. Isolate the
    # store’s Client::Unavailable handling while exercising the real HTTP client.
    allow(ConnectedAccounts::AccountClient).to receive(:with_access).and_yield(ConnectedAccounts::Access.new("stored-secret"))
    request = stub_request(:post, CognitumMemory::Client::ENDPOINT.to_s).to_timeout

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))

    expect(result).to eq("")
    expect(request).to have_been_requested
  end

  it "bounds remote collections while rendering prompt context" do
    create_account(owner)
    stub_cognitum(
      "skills" => Array.new(described_class::MAX_CONTEXT_ITEMS + 1) { { "summary" => "é" * 100 } }
    )

    result = described_class.prompt_context(Syrus::Plugin::MemoryStore::PromptContext.new(user: owner, repository_ids: []))

    expect(result.bytesize).to eq(described_class::MAX_CONTEXT_BYTES)
    expect(result).to be_valid_encoding
  end

  it "describes Cognitum's approval boundary in chat instructions" do
    text = described_class.chat_instructions(Syrus::Plugin::MemoryStore::ChatInstructionsContext.new(request_id: nil))

    expect(text).to include(
      "human-approved", "cognitum_write_memory", "Never claim",
      "reconnect Cognitum with a write-capable key", "Retrieval continues working"
    )
  end
end
