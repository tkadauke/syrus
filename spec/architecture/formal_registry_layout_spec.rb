require "rails_helper"
require "yaml"
require Rails.root.join("lib/syrus/formal_coverage")

RSpec.describe "Formal registry layout" do
  it "keeps every core model and coverage item in its own file" do
    mirror_files = Dir.glob(Rails.root.join("formal/mirrors/*.yml")).reject { |path| File.basename(path).start_with?("_") }
    item_files = Dir.glob(Rails.root.join("formal/coverage/items/*.json"))

    expect(Rails.root.join("formal/mirrors.yml")).not_to exist
    expect(Rails.root.join("formal/coverage/coverage.json")).not_to exist
    expect(mirror_files.size).to eq(132)
    expect(item_files.size).to eq(182)
    expect(mirror_files).to all(satisfy { |path| YAML.safe_load_file(path).fetch("models").one? })
    expect(item_files).to all(satisfy { |path| JSON.parse(File.read(path)).fetch("id") == File.basename(path, ".json") })
  end

  it "preserves the split coverage inventory" do
    coverage = Syrus::FormalCoverage.load(Rails.root.join("formal/coverage"))

    expect(coverage.fetch("areas").size).to eq(18)
    expect(coverage.fetch("items").size).to eq(182)
    expect(coverage.fetch("needs_you").size).to eq(55)
  end

  it "uses per-model manifests for every bundled plugin" do
    legacy = Dir.glob(Rails.root.join("plugins/*/formal/mirrors.yml"))
    manifests = Dir.glob(Rails.root.join("plugins/*/formal/mirrors/*.yml")).reject { |path| File.basename(path).start_with?("_") }

    expect(legacy).to be_empty
    expect(manifests).to all(satisfy { |path| YAML.safe_load_file(path).fetch("models").one? })
  end

  it "keeps new plugin coverage items in independent files" do
    item_files = Dir.glob(Rails.root.join("plugins/*/formal/coverage/items/*.json"))

    expect(item_files).to all(satisfy { |path| JSON.parse(File.read(path)).fetch("id") == File.basename(path, ".json") })
    item_files.group_by { |path| Pathname.new(path).dirname.dirname.dirname }.each do |formal_dir, paths|
      loaded_ids = Syrus::FormalCoverage.load_plugin(formal_dir).fetch("items").map { |item| item.fetch("id") }
      expect(loaded_ids).to include(*paths.map { |path| File.basename(path, ".json") })
    end
  end
end
