require "rails_helper"

RSpec.describe PluginInstallation do
  let_it_be(:release) do
    PluginRelease.create!(name: "weather", version: "1.0.0", content_digest: "a" * 64,
      source: "bundled", trust_label: "official", size_bytes: 0)
  end

  it "publishes after desired state is created, changed, and removed" do
    installation = nil
    expect {
      installation = described_class.create!(plugin_name: "weather", plugin_release: release)
    }.to change { PluginDesiredState.current.revision }.by(1)
    expect { installation.update!(fleet_quarantined: true) }.to change { PluginDesiredState.current.revision }.by(1)
    expect { installation.destroy! }.to change { PluginDesiredState.current.revision }.by(1)
  end

  it "requires the installation identity to match its release" do
    installation = described_class.new(plugin_name: "different", plugin_release: release)

    expect(installation).not_to be_valid
    expect(installation.errors).to have_key(:plugin_name)
  end

  it "publishes when the selected release metadata changes" do
    described_class.create!(plugin_name: "weather", plugin_release: release)

    expect { release.update!(trust_label: "verified") }.to change { PluginDesiredState.current.revision }.by(1)
  end

  it "does not enable an uploaded release before its artifact is verified" do
    uploaded = PluginRelease.create!(name: "uploaded", version: "1.0.0", content_digest: "b" * 64,
      source: "upload", trust_label: "unsigned_local", size_bytes: 12)

    installation = described_class.new(plugin_name: "uploaded", plugin_release: uploaded)

    expect(installation).not_to be_valid
    expect(installation.errors).to have_key(:plugin_release)
  end

  it "refuses to select a release revoked by the cached trust store" do
    release.update!(publisher_key_fingerprint: "a" * 64)
    trust_store = Syrus::PluginPackage::TrustStore.new("revoked_keys" => [ "a" * 64 ])
    allow(Syrus::PluginPackage::TrustStore).to receive(:cached).and_return(trust_store)

    installation = described_class.new(plugin_name: "weather", plugin_release: release)

    expect(installation).not_to be_valid
    expect(installation.errors).to have_key(:plugin_release)
  end

  it "accepts only supported process roles, with an empty list meaning all roles" do
    expect(described_class.new(plugin_name: "weather", plugin_release: release, roles: [])).to be_valid
    expect(described_class.new(plugin_name: "weather", plugin_release: release, roles: %w[web sidecar])).to be_valid

    installation = described_class.new(plugin_name: "weather", plugin_release: release, roles: %w[database])
    expect(installation).not_to be_valid
    expect(installation.errors).to have_key(:roles)
  end
end
