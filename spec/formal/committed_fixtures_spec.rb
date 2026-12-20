require "rails_helper"

# Every committed conformance fixture has the shared shape the oracle writes
# (formal/ORACLE.md, Part 2), so FormalConformance can read any of them. The
# oracle itself is not needed: formal CI checks the files are current.
RSpec.describe "Committed conformance fixtures" do
  paths = FormalConformance.all_fixture_paths

  it "finds the core fixtures through the core package" do
    expect(paths.map { |path| path.relative_path_from(Rails.root).to_s }).to include(
      "formal/fixtures/auto_approval.json", "formal/fixtures/ready_set.json", "formal/fixtures/plugin_deletion.json"
    )
  end

  it "finds each fixture once when a package has per-model manifests" do
    expect(paths).to eq(paths.uniq)
    expect(paths.count { |path| path == Rails.root.join("formal/fixtures/repository_content_chain.json") }).to eq(1)
  end

  paths.each do |path|
    name = path.basename(".json").to_s

    it "#{path.relative_path_from(Rails.root)} names itself and holds input/output cases" do
      data = JSON.parse(path.read)

      expect(data.fetch("model")).to eq(name)
      expect(data.fetch("mode")).to be_in(%w[fixture sampled])
      expect(data.fetch("cases")).not_to be_empty
      expect(data.fetch("cases")).to all(match("input" => anything, "output" => a_kind_of(Hash)))
    end
  end

  it "merges each case's input and output for field access" do
    expect(FormalConformance.cases("auto_approval")).to include(
      { "job_state" => "running", "pull_request" => true, "steps_remaining" => false, "job_state_after" => "approved" }
    )
  end

  it "refuses a fixture that is not committed" do
    expect { FormalConformance.fixture("no_such_model") }.to raise_error(ArgumentError, /no committed fixture/)
  end

  it "refuses a case whose input and output share a field" do
    fixture = Rails.root.join("formal/fixtures/auto_approval.json")
    allow(FormalConformance).to receive(:fixture_path).and_return(fixture)
    allow(fixture).to receive(:read).and_return(JSON.generate(
      model: "auto_approval", mode: "fixture", cases: [ { input: { x: 1 }, output: { x: 2 } } ]
    ))

    expect { FormalConformance.fixture("auto_approval") }.to raise_error(ArgumentError, /share x/)
  end

  it "places each package's fixtures inside the package" do
    manifests = Syrus::FormalMirrors.manifests(Rails.root)
    core = manifests.find { |manifest| manifest.base.empty? }
    plugin = manifests.find { |manifest| manifest.base == "plugins/local_backups" }

    expect(core.fixtures_dir).to eq("formal/fixtures")
    expect(plugin.package_dir).to eq("plugins/local_backups/formal")
    expect(plugin.fixtures_dir).to eq("plugins/local_backups/formal/fixtures")
  end
end
