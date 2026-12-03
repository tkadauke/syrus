require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe "Cognition memory plugin" do
  let(:plugin) { syrus_plugin(__dir__ + "/..") }

  it "is a valid default-disabled plugin with a clean host surface" do
    expect(plugin).to be_plugin_loaded
    expect(plugin).to have_valid_plugin_manifest
    expect(plugin).to have_clean_plugin_host_surface
  end

  it "documents confirmation-gated writes and credential upgrades for operators and users" do
    plugin_docs = Rails.root.join("plugins/cognition_memory/docs/syrus_docs/cognition_memory.md").read
    public_docs = Rails.root.join("website/src/content/docs/plugins.md").read

    expect(plugin_docs).to include("cognition.write", "not silently upgraded", "Only Cognition's `saved` result")
    expect(public_docs).to include("write-capable key", "silently widened", "confirmed saved outcome")
  end

  it "declares separate read and write scopes without changing stored account grants" do
    manifest = Syrus::PluginRegistry.all_plugins.find { |entry| entry.name == "cognition_memory" }
    provider = manifest.provides.fetch("connected_accounts:provider").sole

    expect(provider.fetch(:scopes)).to include(
      include(key: "cognition.read", read_only: true),
      include(key: "cognition.write", read_only: false)
    )
    expect(provider.fetch(:settings_notice)).to include("Existing retrieval-only", "reconnect")
  end
end
