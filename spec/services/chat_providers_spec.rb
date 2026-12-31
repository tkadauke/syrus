require "rails_helper"

RSpec.describe ChatProviders do
  before do
    PluginRecord.find_or_create_by!(name: "muse_agent").update!(enabled: true, default_enabled: false, disableable: true)
  end

  describe ChatProviders::Base do
    it "does not crash when an anonymous provider class uses the fallback key" do
      provider_class = Class.new(described_class)

      expect(provider_class.provider).to eq("unknown")
    end
  end

  it "resolves configured chat provider adapters" do
    expect(described_class.for("agy")).to eq(ChatProviders::Agy)
    expect(described_class.for("claude")).to eq(ChatProviders::Claude)
    expect(described_class.for("codex")).to eq(ChatProviders::Codex)
    expect(described_class.for("muse")).to eq(ChatProviders::Muse)
  end

  it "resolves exact provider aliases to their canonical adapter" do
    allow(ChatProviders::Codex).to receive(:provider_aliases).and_return([ "codex-legacy" ])

    expect(described_class.for("codex-legacy")).to eq(ChatProviders::Codex)
    expect(described_class.canonical_key("codex-legacy")).to eq("codex")
  end

  it "does not normalize blank or mixed-case identifiers into a provider" do
    expect { described_class.for("") }.to raise_error(ChatProviders::ConfigurationError)
    expect { described_class.for("Codex") }.to raise_error(ChatProviders::ConfigurationError)
  end

  it "lists chat provider keys from enabled plugins" do
    keys = described_class.provider_keys
    expect(keys).to include("agy", "claude", "codex", "muse")
    expect(keys).to match_array(Syrus::Plugin::ServiceProvider.providers(:chat_provider).map(&:provider_key))
    keys.each { |key| expect(described_class.canonical_key(key)).to eq(key) }
  end

  it "raises for unknown chat providers" do
    expect {
      described_class.for("oracle")
    }.to raise_error(ChatProviders::ConfigurationError)
  end
end
