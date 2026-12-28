require "rails_helper"

RSpec.describe CodexModelCatalog do
  def catalog_in(home, body)
    File.write(File.join(home, "models_cache.json"), body)
    described_class.for(home)
  end

  it "answers from the models Codex fetched for the account" do
    Dir.mktmpdir do |home|
      catalog = catalog_in(home, { fetched_at: "2026-12-28T23:33:16Z", models: [ { slug: "model-a" }, { slug: "model-b" } ] }.to_json)

      expect(catalog.includes?("model-b")).to be true
      expect(catalog.includes?("retired-model")).to be false
    end
  end

  it "gives no answer without a usable catalog" do
    Dir.mktmpdir do |home|
      expect(described_class.for(home).includes?("model-a")).to be_nil
      expect(catalog_in(home, "{not json").includes?("model-a")).to be_nil
      expect(catalog_in(home, { models: [] }.to_json).includes?("model-a")).to be_nil
      expect(catalog_in(home, { models: [ { slug: "model-a" } ] }.to_json).includes?(" ")).to be_nil
    end
    expect(described_class.for(nil).includes?("model-a")).to be_nil
  end
end
