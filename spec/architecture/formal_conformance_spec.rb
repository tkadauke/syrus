require "rails_helper"
require "tmpdir"
require Rails.root.join("lib/syrus/formal_mirrors")

# Every mirrored Lean model declares how its conformance with the Ruby is
# checked (formal/ORACLE.md, Part 1), in a `conformance:` block of its
# package's mirrors.yml. A missing block reads as `pending`. These examples
# hold each declaration to the committed files it names, so the suite needs no
# Lean: formal CI separately checks that each fixture is the oracle's answer.
RSpec.describe "Formal conformance declarations" do
  root = Rails.root
  entries = Syrus::FormalMirrors.models(root)
  declared = entries.select { |entry| entry.conformance.declared }

  def label(entry) = "#{entry.model_path} (#{entry.manifest.path})"

  it "reads every model's declaration" do
    expect(entries).not_to be_empty
    expect(entries.map { |entry| entry.conformance.mode }).to all(be_in(Syrus::FormalMirrors::MODES))
  end

  it "uses only the known modes" do
    unknown = declared.reject { |entry| Syrus::FormalMirrors::MODES.include?(entry.conformance.mode) }
      .map { |entry| "#{label(entry)}: #{entry.conformance.mode.inspect}" }
    expect(unknown).to be_empty, "unknown conformance mode:\n  #{unknown.join("\n  ")}"
  end

  it "gives every model without a check a listed reason and a note" do
    bad = declared.select { |entry| entry.conformance.mode == "none" }.filter_map do |entry|
      c = entry.conformance
      next "#{label(entry)}: reason #{c.reason.inspect} is not one of #{Syrus::FormalMirrors::REASONS.join(', ')}" unless Syrus::FormalMirrors::REASONS.include?(c.reason)
      "#{label(entry)}: a `none` model explains itself in `note:`" if c.note.to_s.strip.empty?
    end
    expect(bad).to be_empty, bad.join("\n")
  end

  it "holds every fixture and sampled model to its committed fixture, its spec and its domain note" do
    bad = declared.select { |entry| %w[fixture sampled].include?(entry.conformance.mode) }.flat_map do |entry|
      c = entry.conformance
      problems = []
      problems << "names no `oracle:` model" if c.oracle.to_s.empty?
      problems << "has no `domain:` note (which Ruby inputs the model cannot express, and why they cannot reach the method)" if c.domain.to_s.strip.empty?
      fixture = entry.fixture_path && root.join(entry.fixture_path)
      if fixture&.file?
        data = JSON.parse(fixture.read)
        problems << "#{entry.fixture_path} is for model #{data['model'].inspect}" unless data["model"] == c.oracle
        problems << "#{entry.fixture_path} is a #{data['mode'].inspect} fixture" unless data["mode"] == c.mode
      elsif c.oracle.present?
        problems << "#{entry.fixture_path} is not committed (formal/regenerate-fixtures)"
      end
      spec = entry.spec_path && root.join(entry.spec_path)
      if spec.nil? || !spec.file?
        problems << "spec #{entry.spec_path.inspect} does not exist"
      elsif c.oracle.present? && !spec.read.include?(%("#{c.oracle}"))
        problems << "#{entry.spec_path} never reads the #{c.oracle.inspect} fixture"
      end
      problems.map { |problem| "#{label(entry)}: #{problem}" }
    end
    expect(bad).to be_empty, bad.join("\n")
  end

  it "keeps every conformance spec inside the package's owner" do
    escaping = declared.select { |entry| entry.conformance.spec }.filter_map do |entry|
      spec = root.join(entry.spec_path).expand_path.to_s
      owner = entry.manifest.base.empty? ? root.to_s : root.join(entry.manifest.base).expand_path.to_s
      inside_owner = spec.start_with?("#{owner}/")
      inside_owner &&= !spec.start_with?("#{root.join('plugins').expand_path}/") if entry.manifest.base.empty?
      "#{label(entry)}: #{entry.spec_path} is outside its owning package" unless inside_owner
    end
    expect(escaping).to be_empty, escaping.join("\n")
  end

  it "runs every simulator model's spec only where the oracle is built" do
    bad = declared.select { |entry| entry.conformance.mode == "simulator" }.filter_map do |entry|
      spec = entry.spec_path && root.join(entry.spec_path)
      next "#{label(entry)}: spec #{entry.spec_path.inspect} does not exist" unless spec&.file?
      "#{label(entry)}: #{entry.spec_path} is not tagged :lean_oracle" unless spec.read.include?(":lean_oracle")
    end
    expect(bad).to be_empty, bad.join("\n")
  end

  it "points every interleaving model at an existing spec that uses the shared helper" do
    bad = declared.select { |entry| entry.conformance.mode == "interleaving" }.flat_map do |entry|
      spec = entry.spec_path && root.join(entry.spec_path)
      problems = []
      problems << "spec #{entry.spec_path.inspect} does not exist" unless spec&.file?
      problems << "#{entry.spec_path} does not use run_concurrent_writers" if spec&.file? && !spec.read.include?("run_concurrent_writers")
      problems << "has no `domain:` note describing the forced interleaving" if entry.conformance.domain.to_s.strip.empty?
      problems.map { |problem| "#{label(entry)}: #{problem}" }
    end
    expect(bad).to be_empty, bad.join("\n")
  end

  # A simulator model's input is exported from records, so how each field is
  # derived is as much part of the check as the comparison.
  it "names every simulator model's oracle model and how its input is exported" do
    bad = declared.select { |entry| entry.conformance.mode == "simulator" }.flat_map do |entry|
      c = entry.conformance
      problems = []
      problems << "names no `oracle:` model" if c.oracle.to_s.empty?
      problems << "has no `domain:` note (how each input field is exported from records, and what is left out)" if c.domain.to_s.strip.empty?
      problems.map { |problem| "#{label(entry)}: #{problem}" }
    end
    expect(bad).to be_empty, bad.join("\n")
  end

  it "claims every committed fixture exactly once, in its own package" do
    claims = declared.filter_map { |entry| entry.fixture_path }
    duplicated = claims.tally.select { |_, count| count > 1 }.keys
    unclaimed = Syrus::FormalMirrors.manifests(root).uniq(&:fixtures_dir).flat_map do |manifest|
      root.glob("#{manifest.fixtures_dir}/*.json").map { |path| path.relative_path_from(root).to_s }
    end - claims

    expect(duplicated).to be_empty, "fixtures claimed by more than one model: #{duplicated.join(', ')}"
    expect(unclaimed).to be_empty, "fixtures no conformance block claims: #{unclaimed.join(', ')}"
  end

  # FormalConformance finds fixtures through mirrors.yml, regenerate-fixtures
  # through the lakefiles; a package with an oracle but no manifest would have
  # fixtures no spec can see.
  it "gives every package that builds an oracle mirror manifests" do
    packages = [ [ root.join("formal"), "syrus_oracle" ] ] +
      Syrus::FormalMirrors.plugin_directories(root).map { |directory| [ directory.join("formal"), "#{directory.basename}_oracle" ] }
    missing = packages.select do |package, exe|
      lakefile = package.join("lakefile.toml")
      lakefile.file? && lakefile.read.match?(/^name = "#{Regexp.escape(exe)}"$/) &&
        !package.join("mirrors.yml").file? && Dir.glob(package.join("mirrors/*.yml")).empty?
    end
    expect(missing.map { |package, _| package.relative_path_from(root).to_s }).to be_empty
  end

  describe "reading and updating a manifest" do
    around do |example|
      Dir.mktmpdir do |dir|
        @tmp = Pathname.new(dir)
        @tmp.join("app").mkpath
        @tmp.join("app/thing.rb").write("class Thing\n  def decide = true\nend\n")
        @tmp.join("formal").mkpath
        example.run
      end
    end

    let(:manifest) { Syrus::FormalMirrors::Manifest.new(path: "formal/mirrors.yml", base: "", models_dir: "formal/SyrusModel") }

    def write_manifest(conformance)
      entry = { "model" => "Thing.lean" }
      entry["conformance"] = conformance if conformance
      entry["mirrors"] = [ { "path" => "app/thing.rb", "owner" => "Thing", "method" => "decide", "sha" => "stale" } ]
      @tmp.join("formal/mirrors.yml").write("# header\n" + { "models" => [ entry ] }.to_yaml.delete_prefix("---\n"))
    end

    def entry
      Syrus::FormalMirrors.build_conformance(YAML.safe_load_file(@tmp.join("formal/mirrors.yml")).fetch("models").first["conformance"])
    end

    it "reads a missing block as an undeclared pending model" do
      write_manifest(nil)

      expect(entry).to eq(Syrus::FormalMirrors::Conformance.pending)
      expect(entry.declared).to be(false)
    end

    it "reads interleaving as a known conformance mode" do
      write_manifest("mode" => "interleaving", "spec" => "spec/models/thing_spec.rb", "domain" => "Two writers meet before lookup.")

      expect(entry.mode).to eq("interleaving")
      expect(Syrus::FormalMirrors::MODES).to include(entry.mode)
    end

    it "keeps the block when bin/formal-mirrors --update rewrites the hashes" do
      block = { "mode" => "fixture", "oracle" => "thing", "spec" => "spec/formal/thing_conformance_spec.rb",
                "domain" => "A long note that YAML may fold across lines when it writes the file back, which must not change its content." }
      write_manifest(block)

      Syrus::FormalMirrors.update_manifest!(@tmp, manifest)

      written = YAML.safe_load_file(@tmp.join("formal/mirrors.yml")).fetch("models").first
      expect(written.fetch("conformance")).to eq(block)
      expect(written.fetch("mirrors").first.fetch("sha")).not_to eq("stale")
    end
  end
end
