require "rails_helper"

RSpec.describe "Monitors plugin registration" do
  let(:manifest) { Syrus::PluginRegistry.all_plugins.find { |plugin| plugin.name == "monitors" } }

  it "registers as an experimental, default-disabled plugin that depends on the credential store" do
    expect(manifest).to be_present
    expect(manifest.experimental?).to be(true)
    expect(manifest.default_enabled).to be(false)
    expect(manifest.depends_on).to include("credential_store")
  end

  it "declares the retention settings with their defaults" do
    settings = Syrus::PluginSettings.for("monitors")

    expect(settings.get("step_result_retention_days")).to eq(90)
    expect(settings.get("artifact_retention_days")).to eq(14)
  end

  it "owns tables that carry its prefix" do
    models = Rails.root.glob("plugins/monitors/app/models/monitors/**/*.rb").filter_map do |path|
      model = path.relative_path_from(Rails.root.join("plugins/monitors/app/models")).sub_ext("").to_s.camelize.constantize
      model if model.is_a?(Class) && model < Syrus::Host::Record && !model.abstract_class?
    end
    expect(models).not_to be_empty

    expect(models.map(&:table_name)).to all(start_with("monitors_"))
  end
end
