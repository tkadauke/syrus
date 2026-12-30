require "rails_helper"
require "open3"
require "yaml"
require Rails.root.join("lib/syrus/formal_coverage")

RSpec.describe "Formal registry layout" do
  it "keeps every core model and coverage item in its own file" do
    mirror_files = Dir.glob(Rails.root.join("formal/mirrors/*.yml")).reject { |path| File.basename(path).start_with?("_") }
    item_files = Dir.glob(Rails.root.join("formal/coverage/items/*.json"))

    expect(Rails.root.join("formal/mirrors.yml")).not_to exist
    expect(Rails.root.join("formal/coverage/coverage.json")).not_to exist
    expect(mirror_files).not_to be_empty
    expect(item_files).not_to be_empty
    expect(mirror_files).to all(satisfy { |path| YAML.safe_load_file(path).fetch("models").one? })
    expect(item_files).to all(satisfy { |path| JSON.parse(File.read(path)).fetch("id") == File.basename(path, ".json") })
  end

  it "preserves the split coverage inventory" do
    directory = Rails.root.join("formal/coverage")
    coverage = Syrus::FormalCoverage.load(directory)

    %w[areas needs_you].each do |key|
      expect(coverage.fetch(key)).to match_array(JSON.parse(directory.join("#{key}.json").read))
    end
    expect(coverage.fetch("items")).to match_array(directory.glob("items/*.json").map { |file| JSON.parse(file.read) })
  end

  it "records decisions for questions about completed coverage items" do
    coverage = Syrus::FormalCoverage.load(Rails.root.join("formal/coverage"))
    done_item_ids = coverage.fetch("items").filter_map { |item| item.fetch("id") if item["status"] == "done" }
    unanswered = coverage.fetch("needs_you").select do |question|
      done_item_ids.include?(question.fetch("item")) && question["decision"].to_s.strip.empty?
    end

    expect(unanswered).to be_empty, "completed coverage items still need decisions: #{unanswered.map { |question| question.fetch("id") }.join(", ")}"
  end

  it "uses per-model manifests for every bundled plugin" do
    legacy = Dir.glob(Rails.root.join("plugins/*/formal/mirrors.yml"))
    manifests = Dir.glob(Rails.root.join("plugins/*/formal/mirrors/*.yml")).reject { |path| File.basename(path).start_with?("_") }

    expect(legacy).to be_empty
    expect(manifests).to all(satisfy { |path| YAML.safe_load_file(path).fetch("models").one? })
  end

  it "keeps the container execution coverage item in its own file" do
    coverage = Rails.root.join("plugins/container_execution/formal/coverage")
    item = coverage.join("items/container-execution-workload-policy.json")

    expect(coverage.parent.join("coverage.json")).not_to exist
    expect(JSON.parse(item.read).fetch("id")).to eq(item.basename(".json").to_s)
    expect(Syrus::FormalCoverage.load(coverage).fetch("items")).to match_array(coverage.glob("items/*.json").map { |file| JSON.parse(file.read) })
  end

  it "includes split plugin coverage in the generated page" do
    Dir.mktmpdir do |dir|
      output = Pathname.new(dir).join("coverage.html")
      stdout, stderr, status = Open3.capture3(
        { "PYTHONDONTWRITEBYTECODE" => "1" },
        "python3", Rails.root.join("formal/coverage/build_page.py").to_s,
        Rails.root.join("formal/coverage").to_s, output.to_s,
        Rails.root.join("formal/coverage/template.html").to_s
      )

      expect(status).to be_success, [ stdout, stderr ].join("\n")
      expect(output.read).to include("container-execution-workload-policy")
    end
  end

  it "keeps new plugin coverage items in independent files" do
    item_files = Dir.glob(Rails.root.join("plugins/*/formal/coverage/items/*.json"))

    expect(item_files).to all(satisfy { |path| JSON.parse(File.read(path)).fetch("id") == File.basename(path, ".json") })
    item_files.group_by { |path| Pathname.new(path).dirname.dirname.dirname }.each do |formal_dir, paths|
      coverage = formal_dir.join("coverage.json").file? ? formal_dir.join("coverage.json") : formal_dir.join("coverage")
      loaded_ids = Syrus::FormalCoverage.load(coverage).fetch("items").map { |item| item.fetch("id") }
      expect(loaded_ids).to include(*paths.map { |path| File.basename(path, ".json") })
    end
  end
end
