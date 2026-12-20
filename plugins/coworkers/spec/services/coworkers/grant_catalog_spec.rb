require "rails_helper"

RSpec.describe Coworkers::GrantCatalog do
  it "aggregates declarations from enabled chat tool set providers" do
    descriptor = described_class::Descriptor.new(
      name: "example.read", label: "Example", description: "Read examples", maximum_policy: "confirm",
      tools: [ "read_example" ], scope_options_callback: nil, scope_label_callback: nil, valid_scope_callback: nil
    )
    provider = Class.new do
      define_singleton_method(:coworker_grants) { [ descriptor ] }
    end
    allow(Syrus::Host::Toolkit).to receive(:chat_tool_sets).and_return([ provider ])

    expect(described_class.fetch("example.read")).to eq(descriptor)
    expect(described_class.policy_allowed?(descriptor, "auto")).to be(false)
    expect(described_class.policy_allowed?(descriptor, "confirm")).to be(true)
  end

  it "does not collect declarations absent from enabled providers" do
    allow(Syrus::Host::Toolkit).to receive(:chat_tool_sets).and_return([])
    expect(described_class.names).not_to include("example.read")
  end

  it "allows every held grant that is on and known, with no separate gate for database grants" do
    entries = [
      { capability: "mysql.read", approval_policy: "confirm" },
      { capability: "k8s.read", approval_policy: "off" },
      { capability: "no.such_grant", approval_policy: "auto" }
    ]
    allow(described_class).to receive(:names).and_return(%w[mysql.read k8s.read])

    expect(described_class.allowed_capabilities(entries)).to eq([ "mysql.read" ])
  end

  it "covers every capability surfaced by the core coworker registry" do
    registry_names = McpToolRegistry.entries(surface: :coworker).map { |entry| entry.capability.to_s }.uniq
    expect(described_class.names).to include(*registry_names)
    expect(described_class.names).to include(*Admin::CapabilitySurfaceRegistry::COWORKER_MCP_CAPABILITIES)
  end
end
