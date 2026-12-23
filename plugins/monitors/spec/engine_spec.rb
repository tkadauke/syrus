require "rails_helper"

RSpec.describe "Monitors plugin registration" do
  let(:manifest) { Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "monitors" } }

  it "registers as an experimental, default-disabled plugin that depends on the credential store" do
    expect(manifest).to be_present
    expect(manifest.experimental?).to be(true)
    expect(manifest.default_enabled).to be(false)
    expect(manifest.depends_on).to eq([ "credential_store" ])
  end

  it "declares the retention settings with their defaults" do
    settings = Syrus::PluginSettings.for("monitors")

    expect(settings.get("step_result_retention_days")).to eq(90)
    expect(settings.get("artifact_retention_days")).to eq(14)
  end

  it "owns tables that carry its prefix" do
    models = [ Monitors::Target, Monitors::Monitor, Monitors::MonitorVersion, Monitors::SharedModule, Monitors::SharedModuleVersion ]

    expect(models.map(&:table_name)).to all(start_with("monitors_"))
  end
end
