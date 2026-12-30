require "rails_helper"
require_relative "../../support/coworker_discovery_descriptors"

RSpec.describe Permissions::CoworkerCapabilityDiscovery do
  include CoworkerDiscoveryDescriptors

  let(:user) { Factories.user }
  let(:context) do
    McpToolContext.new(
      surface: :chat,
      role: AgentRole::COWORKER_CHAT,
      user: user,
      allowed_repository_ids: [ 123 ],
      granted_capabilities: granted_capabilities
    )
  end
  let(:granted_capabilities) { [] }
  let(:tool) { Class.new(MCP::Tool) { tool_name "read_example" } }
  let(:catalog_descriptor) do
    Mcp::CoworkerToolCatalog::Descriptor.new(
      tool_name: "read_example", capability: "example.records", ungated: false,
      tier: :essential, tool: tool, provider: nil
    )
  end

  before do
    allow(McpToolRegistry).to receive(:entry_for).and_call_original
    allow(Syrus::Host::FeatureFlags).to receive(:enabled?).and_call_original
    allow(Mcp::CoworkerToolCatalog).to receive(:all).and_return([ catalog_descriptor ])
  end

  it "reports an eligible ungranted family as requestable with scope, policy, and lock reason" do
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor))

    expect(described_class.new(context).call.map(&:to_h)).to contain_exactly(a_hash_including(
      capability: "example.records",
      operations: [ "example.records/read@v1" ],
      required_scope: a_hash_including(type: :repository),
      effective_policy: "ask",
      state: "requestable",
      lock_reason: "operation_requires_approval",
      blocker: "permission"
    ))
  end

  it "does not collapse available and prohibited families into requestable results" do
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor(roles: [ AgentRole::CHAT_PLANNER ])))

    expect(described_class.new(context).call).to be_empty
    expect(described_class.new(context).call(include_non_requestable: true).sole.to_h).to include(
      state: "prohibited", lock_reason: "role_not_eligible"
    )
  end

  it "reports an effective deny separately from role ineligibility" do
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor(policy: :deny)))

    expect(described_class.new(context).call(include_non_requestable: true).sole.to_h).to include(
      state: "prohibited", lock_reason: "effective_policy_denies"
    )
  end

  {
    plugin_disabled: "provider_plugin_disabled",
    resource_unconfigured: "required_resource_unconfigured",
    unavailable: "provider_unavailable"
  }.each do |availability, reason|
    it "preserves the #{availability} state" do
      unavailable_descriptor = catalog_descriptor.with(availability_state: availability)
      allow(Mcp::CoworkerToolCatalog).to receive(:all).and_return([ unavailable_descriptor ])
      allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor))

      expect(described_class.new(context).call(include_non_requestable: true).sole.to_h).to include(
        state: availability.to_s, lock_reason: reason
      )
    end
  end

  it "consults the facade with the bare feature flag name and hides the tool when it is off" do
    entry = registry_entry(permission_descriptor).with(feature_flag: :example_flag)
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(entry)
    allow(Syrus::Host::FeatureFlags).to receive(:enabled?).with(:example_flag).and_return(false)

    expect(described_class.new(context).call(include_non_requestable: true).sole.to_h).to include(
      state: "unavailable", lock_reason: "provider_unavailable"
    )
    allow(Syrus::Host::FeatureFlags).to receive(:enabled?).with(:example_flag).and_return(true)
    expect(described_class.new(context).call.sole.state).to eq("requestable")
  end

  it "applies the role-specific feature flag through the facade" do
    entry = registry_entry(permission_descriptor).with(feature_flags_by_role: { AgentRole::COWORKER_CHAT => :role_flag })
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(entry)
    allow(Syrus::Host::FeatureFlags).to receive(:enabled?).with(:role_flag).and_return(true)

    expect(described_class.new(context).call.sole.to_h).to include(state: "requestable")
  end

  it "matches queries against tool names and descriptions" do
    searchable = catalog_descriptor.with(description: "Reads customer ledgers")
    allow(Mcp::CoworkerToolCatalog).to receive(:all).and_return([ searchable ])
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor))

    expect(described_class.new(context).call(query: "read_example")).not_to be_empty
    expect(described_class.new(context).call(query: "customer ledgers")).not_to be_empty
  end

  it "constructs permission management only once for a multi-operation family" do
    other_tool = Class.new(MCP::Tool) { tool_name "list_examples" }
    other_catalog_descriptor = catalog_descriptor.with(tool_name: "list_examples", tool: other_tool)
    allow(Mcp::CoworkerToolCatalog).to receive(:all).and_return([ catalog_descriptor, other_catalog_descriptor ])
    allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor))
    allow(McpToolRegistry).to receive(:entry_for).with(other_tool).and_return(registry_entry(permission_descriptor))
    allow(Permissions::Management).to receive(:new).and_call_original

    result = described_class.new(context).call.sole

    expect(result.tools).to contain_exactly("read_example", "list_examples")
    expect(result.effective_policy).to eq("ask")
    expect(Permissions::Management).to have_received(:new).with(user).once
  end

  context "when the family has a legacy grant" do
    let(:granted_capabilities) { [ "example.records" ] }

    it "continues to report the unified ask policy" do
      allow(McpToolRegistry).to receive(:entry_for).with(tool).and_return(registry_entry(permission_descriptor))

      expect(described_class.new(context).call.sole).to have_attributes(
        state: "requestable", lock_reason: "operation_requires_approval"
      )
    end
  end
end
