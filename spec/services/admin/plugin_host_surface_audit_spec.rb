require "rails_helper"

RSpec.describe Admin::PluginHostSurfaceAudit do
  it "accepts a public-only built-in inventory" do
    result = Admin::PluginHostSurfaceInventory::Result.new(
      constant: "Syrus::Host::Job", tier: "public", plugins: { "fixture_plugin" => 1 }, count: 1
    )
    inventory = Struct.new(:results).new([ result ])

    expect(described_class.new(inventory:).findings).to eq([])
  end

  it "rejects a built-in plugin reference to an internal constant" do
    result = Admin::PluginHostSurfaceInventory::Result.new(
      constant: "InternalService", tier: "internal", plugins: { "fixture_plugin" => 1 }, count: 1
    )
    inventory = Struct.new(:results).new([ result ])

    expect(described_class.new(inventory:).findings.sole).to include("InternalService", "fixture_plugin", "Syrus::Host")
  end

  it "accepts an explicitly allowlisted internal reference" do
    result = Admin::PluginHostSurfaceInventory::Result.new(
      constant: "ExceptionalService", tier: "internal", plugins: { "fixture_plugin" => 1 }, count: 1
    )
    inventory = Struct.new(:results).new([ result ])
    stub_const("Syrus::PluginHostSurface::INTENTIONAL_INTERNAL_REFERENCES", { result.constant => "fixture" })

    expect(described_class.new(inventory:).findings).to eq([])
  end
end
