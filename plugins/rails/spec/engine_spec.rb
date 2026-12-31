require "rails_helper"

RSpec.describe SyrusRails::Engine do
  describe "PluginRegistry registration" do
    subject(:registration) do
      Syrus::PluginRegistry.all_plugins.find { |r| r.name == "syrus-rails" }
    end

    it "registers itself with Syrus::PluginRegistry" do
      expect(registration).not_to be_nil
    end

    it "registers with the correct metadata" do
      expect(registration.version).to eq(Syrus::Host::PluginApi.default_version)
      expect(registration.description).to eq("Ruby on Rails framework intelligence.")
      expect(registration.category).to eq("language")
    end

    it "registers its Ecosystem provider and keeps its unrelated extension points" do
      ecosystem = Syrus::Plugin::Family.fetch(:ecosystem)
      legacy = ecosystem.legacy_mappings.keys + ecosystem.unmapped_legacy_points
      expect(registration.provides.keys & legacy).to be_empty
      expect(registration.provides.keys).to include(:preview_provider)
      expect(registration.family_provides).to include(
        have_attributes(family: :surface, provider: "SyrusRails::Surface", capabilities: include(:artifact_renderers)),
        have_attributes(family: :toolkit, provider: "SyrusRails::Toolkit", capabilities: include(:workflow_tools)),
        have_attributes(family: :ecosystem, provider: "SyrusRails::Ecosystem", capabilities: include(:prompt_context))
      )
    end

    it "registers both artifact renderers through the Surface family" do
      expect(surface_implementations(:artifact_renderers))
        .to include(SyrusRails::SchemaErdRenderer, SyrusRails::MigrationDiffRenderer)
    end

    it "declares a dependency on the ruby plugin" do
      expect(registration.depends_on).to include("ruby")
    end
  end
end
