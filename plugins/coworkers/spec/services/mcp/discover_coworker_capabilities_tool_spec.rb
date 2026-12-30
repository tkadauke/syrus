require "rails_helper"
require_relative "../../support/coworker_discovery_descriptors"

RSpec.describe Mcp::Tools::DiscoverCoworkerCapabilitiesTool do
  include CoworkerDiscoveryDescriptors

  let(:user) { Factories.user }
  let(:tool) { Class.new(MCP::Tool) { tool_name "read_example" } }
  let(:chat_session) { ChatSession.create!(user: user) }

  def payload(response)
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  it "rejects non-coworker roles" do
    expect(payload(described_class.call(server_context: { chat_session: chat_session }))).to eq(error: "not_authorized")
  end

  it "passes filtering options through and returns the documented state vocabulary" do
    context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user: user,
      allowed_repository_ids: [ Factories.repository(user: user).id ])
    allow(Syrus::Host::ToolContext).to receive(:from_server_context).and_call_original
    allow(Syrus::Host::ToolContext).to receive(:from_server_context).with({ chat_session: chat_session }).and_return(context)
    allow(McpToolRegistry).to receive(:entry_for).and_call_original
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor))
    ledger = Mcp::CoworkerToolCatalog::Descriptor.new(
      tool_name: tool.tool_name, capability: "example.records", description: "Read the ledger",
      ungated: false, tier: :essential, tool:, provider: nil
    )
    allow(Mcp::CoworkerToolCatalog).to receive(:all).and_return([
      ledger, ledger.with(capability: "example.archives", description: "Archived ledger", availability_state: :plugin_disabled),
      ledger.with(capability: "example.unrelated", description: "Read unrelated data")
    ])

    body = payload(described_class.call(
      server_context: { chat_session: chat_session }, query: "ledger", include_non_requestable: true
    ))

    expect(body[:capabilities]).to contain_exactly(
      include(capability: "example.records", state: "requestable"),
      include(capability: "example.archives", state: "plugin_disabled")
    )
    expect(body.fetch(:states)).to include(*%w[available requestable prohibited plugin_disabled resource_unconfigured unavailable])
  end
end
