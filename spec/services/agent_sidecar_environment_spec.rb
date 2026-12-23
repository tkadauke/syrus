require "rails_helper"

RSpec.describe AgentSidecarEnvironment do
  # Regression: a macOS worker keeps its Bundler settings in a shared
  # BUNDLE_APP_CONFIG directory. The stdio MCP sidecar was not given it, so
  # Bundler read the release's own .bundle/config, found none of the gems,
  # and every Run that fell back to the sidecar lost its tools at boot.
  it "forwards the Bundler config directory the worker boots with" do
    env = { "BUNDLE_PATH" => "/opt/syrus/shared/bundles/ruby", "BUNDLE_APP_CONFIG" => "/opt/syrus/shared/bundle-config" }

    expect(described_class.build(env: env)).to include("BUNDLE_APP_CONFIG" => "/opt/syrus/shared/bundle-config")
    expect(described_class.build_boot(env: env)).to include("BUNDLE_APP_CONFIG" => "/opt/syrus/shared/bundle-config")
  end
end
