require "rails_helper"
require_relative "support/cognitum_requests"

RSpec.describe CognitumMemory::WriteMemoryTool do
  include CognitumRequests

  let(:user) { Factories.user }

  before { user.update!(memory_store_provider: "cognitum") }

  it "turns 'memorize this: I have six dogs' into a confirmed Cognitum write" do
    account = create_account(user, scopes: %w[cognition.read cognition.write], read_only: false)
    allow(ConnectedAccounts::AccountClient).to receive(:with_access).and_call_original
    stub_cognitum("status" => "saved", "message" => "stored")

    result = described_class.call(content: "I have six dogs", server_context:)

    expect(result).not_to be_error
    expect(WebMock).to have_requested(:post, CognitumMemory::Client::ENDPOINT.to_s).with { |request|
      JSON.parse(request.body)["params"] == { "name" => "cognition_remember", "arguments" => { "text" => "I have six dogs" } }
    }
    expect(result.content.sole).to include(text: "Saved to Cognitum.", status: "saved")
    expect(ConnectedAccounts::AccountClient).to have_received(:with_access).with(hash_including(
      account:, scopes: [ "cognition.write" ], purpose: "Write user-approved Cognitum memory"
    ))
  end

  it "reports an upstream draft without claiming persistence" do
    create_account(user, scopes: %w[cognition.read cognition.write], read_only: false)
    stub_cognitum("status" => "drafted")

    result = described_class.call(content: "I have six dogs", server_context:)

    expect(result.content.sole).to include(status: "drafted", text: a_string_including("not been approved or saved"))
  end

  it "returns actionable guidance and makes no request for a read-only key" do
    create_account(user, scopes: %w[cognition.read], read_only: true)

    result = described_class.call(content: "I have six dogs", server_context:)

    expect(result).to be_error
    expect(result.content.sole.fetch(:text)).to include("Reconnect", "retrieval remains available")
    expect(WebMock).not_to have_requested(:post, CognitumMemory::Client::ENDPOINT.to_s)
  end
end
